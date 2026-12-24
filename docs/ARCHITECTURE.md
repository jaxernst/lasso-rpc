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
  and remaining dispatch budget still apply.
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

1. a held `eth_getLogs` range-limit error, keeping the one with the tightest range cap;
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
reach the caller unchanged. `LassoCore.Request.ErrorChoice` names the rendered choice: a held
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
`completeness` and `log_contents` are `verified` only when the served answer matched verified
block evidence and each checked block was named either by the caller, through a `blockHash`
filter, or by another known operator than the answering upstream's, whose header supplied the
evidence (see [Log evidence check](#log-evidence-check)). A numbered block whose evidence came
from the answering upstream's operator leaves the answer unverified, so a pinned request, or one
on a chain with a single provider, is never verified by number. Verified by number means another
operator names the same block now, not that the block is final: a reorg can still replace it. `verify_logs` names the level
of a request the check started for, and is absent otherwise, so a request at `off` gets the same
`log_check` as without the check. A request at `full` can still return an unverified answer. At
`off`, the ordinary row filter check still runs. `completeness`
and `log_contents` concern the matching logs committed by the checked blocks' receipts.
`transactionHash` is outside that commitment.
`checked_blocks` lists those blocks' hashes and `evidence_basis` says to whom their evidence is
credited. An upstream's operator is inferred from a known vendor or else its endpoint's host, as
`SiblingLast.operator/1` reads it, so one company under unrelated domains still counts twice.
The key covers every URL the provider is configured with, whichever transport carried a read: a
provider whose HTTP and WebSocket URLs yield different keys, or one of whose URLs yields none, has
an unknown operator.
`same_source` means evidence for at least one checked block was credited to the answering
upstream's operator, or to an upstream whose operator is unknown; a verified answer carries it
only for a block the caller named by hash, which the hash binds and no other operator confirmed.
`independent` means every checked block was credited to another known operator than the
answering upstream's. Both verdicts apply to the checked hashes; `canonicality` stays `unverified`. Any other answer,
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
are not committed by the receipts root, so a disagreeing `transactionHash` is counted and
never convicts; the answer is unverified as `transaction_hash_mismatch`. Receipts that
name no transaction leave the rows' names unjudged. A bound header is not shown to be canonical. A header's bloom can rule a
filter out for its block without receipts; a positive bloom proves nothing.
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
block by block, without either answer's rows. [Settlement](#wide-log-answer-settlement) calls
it inside the request and [observation](#log-answer-observation) at runner finish. Asked for it,
the envelope decoder's pass that folds rows into the filter summary also folds them
into one entry per block (`Lasso.Core.Transport.LogBlocks`): its number, the 32 bytes of its
hash, its `blockTimestamp`, its row count and a SHA-256 over its rows in order. A row
contributes `logIndex` and `transactionIndex` as integers, `address`, `topics`, `data` and
`transactionHash` as lower-case hex, and `removed` only when true; other keys and key order are
left out. For otherwise comparable entries with the same block hash, different timestamps count
as a content difference when both sides supply one. Each is read as seconds first: a value
above 99,999,999,999 is in milliseconds and keeps its whole seconds. A timestamp omitted by one
side does not by itself make the entries differ. Unasked, the pass computes nothing more than
before. Settlement asks for it on the HTTP transport's own pass over each answer, so the
digests cost no second read; observation reads the selected answer again in its watcher.

`compare/3` takes both lists and the range the request named. Within it, a block is
`:content` (same hash, other rows), `:fork` (another hash), `{:only, side}`, `:order` (out of
ascending order or given twice) or `:unread`. A row spelling the digest does not read, such as
a case variant of a field name, a repeated key, a quantity that is no hex string or has
leading zeros, or more than four topics, makes its block `:unread`, never equal, so it can cost a proof of that block but
cannot hide a difference. A side is cut short when it is a per-block prefix of the other. The
comparison never says which side is right; proving the differing blocks
([Log proofs](#log-proofs)) does. Rows outside the range are the filter check's to catch: an
answer is compared only after passing it, and one that fails it is a failed attempt.

### Wide log answer settlement

The rule fits in three sentences. The first provider's answer is given up only when receipts
disprove it, or when its own provider says it hasn't reached the block. When both sides stand
behind different blocks, the caller gets the retryable error, unless another operator backs the
first provider's block. Every answer that nothing settled says so.

So the peer is served in three cases only:

1. The first provider failed: `not_compared` with reason `lane_failed` or `deadline`.
2. Receipts disprove the first provider's answer, and no other operator's header refutes the
   peer: `other_disproven`.
3. The first provider says it hasn't reached the block, and nothing known contradicts it:
   `not_compared` with reason `behind`.

The rest of this section says how.

On a chain whose profile sets `verify_logs: full`, a client's unpinned, non-batch numeric
`eth_getLogs` range of three or more blocks gets an attempted comparison with a provider that
has a different inferred operator key before it is served, unless `:lasso, :log_quorum` is
`:observe` ([Log answer observation](#log-answer-observation)) or `:lasso, :log_evidence` is
`false`. The runner runs `LassoCore.Engine` with its `{:log_quorum, settings}` policy: beside
the lane's first send it starts a peer that repeats the client's request in a monitored helper,
on a send reserved beyond the lane's allowance, and waits for both answers in the request
process. The peer's send is counted apart from the lane's, so the lane's first attempt keeps the
60% share of the remaining time that leaves room to fail over.

The peer is the next candidate `LassoCore.Engine.Quorum.eligible?/2` admits, as for
observation, with two differences: a provider with a declared request budget may be the peer
when it can take a call now and at least half its burst stays free, a floor its send's debit
enforces atomically on the shared bucket, and a candidate whose tracked head is below the
range's end is taken only when no other is. It must pass the same circuit, history and block
range limits ordinary routing applies, and get a send reservation and provider capacity; a
candidate that fails one is passed over for the next, up to 16 candidates, and only the one
chosen is sent to. Peer selection runs before the lane's send and reads only stored state: a
candidate's circuit counts as closed only when its breaker has published it closed, so a
breaker that is half-open or busy passes the candidate over and never delays the lane. Digests
come from the HTTP transport's own read; `:lasso, :log_quorum_max_bytes` does not apply to an
answer whose digests the HTTP decoder supplied, and limits only the fallback parse of one
without them. The ordinary response limit and the half-of-in-flight-bytes gate bound the peer's
held answer. No peer is sent from a WebSocket lane or while the node's attempts or response
bytes in flight are over half its limits.

The lane keeps its failover, except to the provider the peer holds, and a lane that fails over is compared on the provider that
answered. A peer gets up to 500 ms after the lane's answer, and waits and proofs end 50 ms
before the request deadline. Equal answers are served. A difference is proven for up to eight
blocks by `LogEvidence.prove/5`, whose fetches hold at most 8 of the node's 32 evidence slots
and wait for a free one until the proof's own deadline. The side the proof did not contradict
is served, from whichever provider sent it. Two contradicted answers, or a difference no proof
settles in time, end in a retryable `-32000` error with reason `sources_disagree`. Merged
answers are never served. A comparison that could not happen (no eligible peer, a peer that is
late, refused or failed, a lane that failed while the peer answered) never fails the request:
the answer at hand is served. A lane error that Lasso returns at once without a comparison,
such as invalid params, is returned at once and the peer is cancelled; when the lane fails in a
way failover covers and runs out of candidates, the peer's answer is awaited until the
request's wait ends and served. A peer report that has already arrived is read before any lane
result, so a lane that ends at the deadline is settled against the peer's answer. A peer's failure ranks in the lane's error choice as another
candidate's would. When every provider refuses, a range or size refusal from any of them,
whether translated range advice or the provider's own message refusing the range's width or
its result's size, wins over every other error, so a compared request never answers a 500
over it. Between two such refusals the narrower declared cap wins, and on equal caps the
earlier send. Otherwise the preferred error is chosen as without a comparison, else the
failure from the latest send by dispatch ID, whichever arrives last. The peer is sent second,
but it need not be the candidate the walk alone would try second: the walk may try a sibling
of the lane's operator, a candidate with a declared budget or one whose head is below the
range there first, so the latest send can name another provider's error than the check off
would, and where the walk alone skips its last candidate on a declared limit and reports
`upstream_attempts_exhausted`, a compared request answers with the failure it holds. A
terminal error from the primary walk ends the request immediately. A terminal error from the
peer enters error selection, so a held range error wins over invalid params from the peer.

A contradicted answer is ruled out before lag is considered: two contradicted answers end in
the dispute error, and one is never served, whichever side is short. A side whose only
difference is a missing tail is then behind rather than in dispute when its own provider lacks
the first missing block: its own header read in the proof found no such block, or the tracked
head of the instance that answered, recorded with its observation time when that attempt was
sent and fresh then by its observation's own window, is below it. Each answer keeps its own
snapshot across failover and missing-block recovery. A header read showing that provider
reached the block rules lag out whatever its head says, and a failed or missing lookup shows
nothing. Two calls to one provider can land on machines a block or two apart, so a null header
shows lag only when nothing known contradicts it: a fresh tracked head at or above the block,
or a header that provider returned at or above it, rules lag out, and a request that would
otherwise have ended behind ends in the dispute error with reason `header_gap` unless the lane
holds every row the peer has. A tracked head or a null header is evidence of lag, not proof
that any block is canonical. Between two answers the proof contradicted nowhere, the tail the shorter lacks was
never compared, so the answer is marked `not_compared` with reason `behind` and
`not_compared_from`. For a lagging provider, `not_compared_from` is the first height at which
only the longer answer returned logs, inclusive. Earlier returned rows agreed. The field does
not establish how far the lagging provider had indexed. A proof at that height can select the
answer to serve. The longer is served when the proof matched it on that block and the header
of a third operator, read beside the short side's own header at no extra cost, named no
other block there; the lane's is served otherwise. The match decides which answer is served
but does not extend the comparison. With only two operators answering, the evidence for that
block may be the longer side's own operator's, so a behind lane can lose to the peer's longer
answer on the peer's own evidence; the answer is marked `not_compared` from that block either
way. When the shorter answer is contradicted, the longer is served, marked `other_disproven`
with `not_compared_from` at that same height. When the longer is contradicted, the behind
lane's answer is served marked not compared from the first block it lacks, but a contradicted
longer lane leaves only the peer's known-incomplete answer, so the request ends in the dispute
error.

A contradicted side does not by itself make the other side right. When sides name different
blocks, the proof already reads one third operator's headers by number at the differing
heights. If that header names a block the remaining side's rows are not of (rows naming or bound
to another hash, or rows that evidence of the named block contradicts), there is evidence
against both answers, and the request ends in the dispute error with reason
`third_named_other`, unless the remaining side is the lane and the peer's own header names the
lane's block there: another operator then backs it. A late or absent third header counts against no one,
and the rule adds no read. The cost falls where the third operator shares the contradicted side's fork: an honest
lane that would have been served becomes the retryable error. Lasso accepts that cost because
two providers agreeing prove nothing against a third: in a reorg every lagging provider holds
the same abandoned block, so a third header naming the peer's block is as likely lag as truth.

At every height where the answers name different blocks or only one has rows, the proof also
reads each side's own header by number from the provider that answered it, at the same time as
the evidence and within the proof's fetch slots and deadline. A provider can answer logs from
one node and headers by number from another, so an own header naming another block convicts
nothing by itself. Rows their own header disowns are judged by the receipts of the block they
name, fetched by hash with the other side's provider asked last: only receipts that disagree
contradict the side. A block no instance produces, a failed fetch or a late one convicts no one,
since a null from a third operator may only mean it is on the other branch. An own header with no block at the height is that provider's lag
evidence, as the lag rule above reads it. These reads add at most two header fetches per such
height, and one block fetch by hash per disowned block the proof did not already hold.

Lasso infers an operator key from the known vendor or endpoint host. A third witness needs a
key distinct from both answering keys. One company can appear under unrelated domains.

Receipts from a third operator show that rows belong to a real block, not that the block is on
the chain, so they never serve the peer. When neither answer is contradicted or behind, the
lane is served `not_compared` with reason `unsettled` when all differing blocks fit within the
eight-block proof cap, the proof matched the lane on every differing block and matched the peer
nowhere, and, at each differing height, the evidence came from a route with a third operator
key. Different heights
can have different evidence sources. Evidence from any instance of either answering operator,
or from one whose operator is unknown, does not count: an endpoint can't vouch for another with
the same key. The proof's block reads go to every instance of either answering operator last.
The peer's own header naming a different block, or a different block hash in its rows, is fork
evidence and keeps the dispute. Where the lane's own header is late, missing or null under a
fresh head, the peer is not served: the lane is served if it holds every row the peer has, and
otherwise the request ends in the error. Two
answers the proof both matched stay disputed. Completeness stays unverified.

Rows a block's receipts cannot judge, at a transaction index at or past the block's last
receipt or in a block whose bloom rules the filter out, as logs some chains add outside the
receipts are, settle nothing. A side never loses on them and never wins on them: a block where
either answer has such rows is settled for neither side, and when every difference is such a
block the lane's answer is served as without a comparison, marked `not_compared` with reason
`beyond_receipts`. A difference elsewhere keeps the dispute.

Answers that name different blocks at a height are told apart by one instance of a third
operator. When neither answer is contradicted or behind and one side's rows name another block
somewhere, Lasso reads headers by number for every differing height, all at once, from one
instance of a known operator that answered neither side, within the request's routing scope,
the proof's fetch slots and its deadline; an instance that does not return them all in time
gives way to the next, which is asked for all of them again. Where an answer has no evidence
yet of the block that instance names, such as a block in which only the other answer has rows,
that block's evidence is fetched by hash and the answer's rows are judged against it. When that
instance's validated header names, at every differing height, the block whose evidence the
lane's rows matched there, or a header of another operator than the lane's, that instance's or
the peer's own, names the block the lane's rows name at every difference but those where only
the lane has rows, the lane's answer is served marked `not_compared` with reason `unsettled`:
another operator backs it, but backing is a count, not a proof. Nothing backs the peer: a third
instance naming the peer's block keeps the dispute. Each differing height
is resolved on its own: where that instance names a block both answers' rows matched, they
differ in what the proof does not authenticate, and the dispute stays. A contradiction
anywhere, a height the proof's cap or deadline left unchecked, a header naming a third block,
heights split between the sides, no header in time, or no instance of another known operator
keeps the dispute, and the error keeps `sources_disagree`.

When a proof ends late or settles nothing and every difference is a block in which only the
lane's answer has rows, the lane's answer holds everything the peer's does. It is served marked
`not_compared` with reason `proof_late` or `unsettled`: the check did not finish. Rows the peer
holds and the lane lacks keep the dispute.

A range that only one provider accepts can't be compared. Lasso serves it and marks it as not
compared; ask for a smaller range to have it checked.

`log_check.comparison` in client metadata says what happened: `status` is `compared` (two
operators agreed), `settled` (every difference was unread and the proof matched both answers
at each), `other_disproven`
(evidence contradicted at least one block in the other answer; Lasso served the remaining
answer, and completeness of the range is unverified) or `not_compared` with a `reason`, which
is `behind`, with `not_compared_from`, when the served answer's tail went uncompared because
one provider lagged, `beyond_receipts` when every difference was in rows the receipts cannot
judge, `proof_late` or `unsettled` when the check did not finish and every difference was a
block only the lane holds rows in, `unsettled` also when the sides named different blocks and
only another operator's header backed the lane's, and `operator_unknown` when the lane's operator is unknown; `peer` names the peer's provider, and `differing_blocks` counts the blocks
that differed and `proven_blocks` those where the proof reached a finding for either side, not
only for the served one. Each such request also emits one `[:lasso, :rpc, :log_quorum,
:outcome]` event with the chain, the `status` as `outcome` and the `reason`, which
`lasso_rpc_log_comparisons_total` counts; it names no provider, host or filter. A reply the
host rewrites carries no `comparison`, though the event still counts it. Agreement is not
proof: completeness and contents stay `unverified` for these ranges. The runner settles a
completed peer as a client attempt and records its normal routing effects. A cancelled peer
contributes no breaker outcome, and a peer whose helper ends without reporting releases its
capacity. Every lease, slot and response byte either side held is released when the request
ends. The proof reads the answers the Engine compared, including a lane answer missing-block
recovery restored.

### Log answer observation

With `:lasso, :log_quorum` set to `:observe`, a client's numeric `eth_getLogs` range of three
or more blocks, on a chain whose profile sets `verify_logs: full`, is observed by a watcher
process (`Lasso.RPC.LogQuorum`). For an eligible, unpinned, non-batch request, the watcher may
send one additional `eth_getLogs`, over HTTP, and when the answers differ, a proof's header and
receipts reads. The serial walk keeps its deadline, send allowance and
reply-selection rules. At finish the runner hands the watcher the selected attempt and returns
without waiting for comparison or proof. The runner starts the watcher beside the lane's first
send while fewer than `:lasso, :log_quorum_max` comparisons (default 2) run on the node;
otherwise it starts none, and `[:lasso, :rpc, :log_quorum, :full]` counts one. Each proof checks up to
eight blocks. Its block fetches and confirmation reads share the node's 32 evidence fetch slots
with client checks.

Peer traffic uses shared capacity: the peer's send takes a provider capacity lease, an attempt
slot and response bytes from the limits client requests use. The peer's outcome leaves breakers
and provider knowledge as they were: its breaker hears a neutral outcome, and it asks for no
probe and records no latency sample, attempt event, head-policy refusal or learned refusal. A
proof's reads are the evidence check's, with its effects: a rate limit on one is recorded for
its provider.
The watcher's helper takes the next candidate the lane would not demote for the method that
`LassoCore.Engine.Quorum.eligible?/2` admits (another provider of a known operator other than
the lane's, over HTTP, without a declared request budget) and whose tracked head, when
known, is not below the range's end, through a closed circuit. An operator is inferred from a known vendor or the
endpoint's host, and separate hostnames alone don't establish separate operators. A lane of
unknown operator gets no peer, in observation and in a request's own comparison, and its
accepted answer is served at once as not compared with reason `operator_unknown`. The peer
sends on a budget and deadline of its own and holds provider capacity only for its send. No
peer is sent from a WebSocket lane, or while response bytes or attempts in flight are over half
the node's limits.

Before the handoff, the watcher waits no longer than the request's own deadline plus 50 ms.
After the watcher processes the handoff, it gives a pending peer up to 500 ms and a proof up to
a further 500 ms. It parses the two answers' block digests only once it holds both, and
compares neither when either is over `:lasso, :log_quorum_max_bytes` (default 4 MiB). `Quorum`
decides, and `LogEvidence.prove/5` reads up to eight differing blocks. The watcher releases the
peer response at finish; a peer still sending then stops once the watcher is gone, and releases
its capacity when its send ends. One `[:lasso, :rpc, :log_quorum]` event reports the verdict
and reason (`too_large` among them, and `{:peer_refused, :behind}` for a peer whose tracked
head is below the range's end), both providers with each one's tracked head relative to the
range's end or `:unknown`, each difference with the proof's result for each side, the
providers disproven, the wait, and the peer's time and bytes. It names no hosts, filters or rows. Each
peer dispatch counts one `[:lasso, :rpc, :log_quorum, :send]` as it starts. Proof reads share
`LogEvidence`'s fetches, so the event doesn't count them.

### Log evidence check

The check is opt-in per chain of a profile: it runs only when the chain of the profile a
request is routed under sets `verify_logs: full`, read once, by `LogEvidence.level/1`, from the
routing plan captured when the request sends its first logs attempt, so a reload after that
changes neither the check nor the level its metadata names.
`off` is the default, and no bundled profile sets another level. With it off, a logs request
makes no evidence read, starts no fetch, writes no cache or ETS entry, waits for nothing and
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
provider for all three methods gets no evidence. A request pinned to a provider takes its next
three candidates instead, so a strict pin reads only its provider. The attempt's own route is
added when the narrowed capture still holds its instance, one route per upstream instance,
opening a channel no request has used yet for at most 500 ms, and the fetch reads the other
instances in the selection's order, then the answering route, and last, in the same order, every
instance whose reads failed in the profile within five minutes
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
runs out of time or returns evidence that does not verify. A numbered block above the chain's
consensus height gets no second route, so polling for a block that does not exist yet costs one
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
fetches. Verified headers and blocks are cached by hash, shared by the chain's profiles, and
evicted oldest first past 64 MB for the node. A header is kept only when nothing is cached
under its hash, so polls of one block neither rewrite nor recount it. An entry is found only by hash, since a header
proves only its own hash: a numbered block always reads its header from a route, and a verified
block already held under that hash is then used and credited to the route that named it. A read
by hash is credited to the instance whose bytes the cache holds, since the caller, not an
upstream, chose the hash. The cache lives in
`Lasso.RPC.LogEvidence.Cache`, which stores each entry encoded with `term_to_binary` and counts
its size, so the bound covers the memory held; decoded, a response's strings can be slices of
the whole response. A match on a block the caller named by hash stands whoever supplied it. A
match on a numbered block credited to the answering upstream's operator, for this request or an
earlier attempt of it, is served as a match but unverified (`own_evidence`): it needs no extra
send, starts no failover and is never held. For each such block, Lasso attempts a header read
from another eligible instance of another known operator within the remaining wait, and a
different verified hash at that height records `sources_disagree`. The headers for both blocks of a
range are read at once, and a route whose reads failed in the last five minutes is not asked,
since every such match would wait on it. The basis records which instance the evidence is
credited to, not every one that agreed with it. Requests share a fetch only within one routing
scope: the same pin, failover setting, upstream transport (HTTP unless the request names one)
and exclusions, so a pinned or excluding request reads
only within its scope, and joins only requests that have the same one.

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
the answer contradicts the evidence. Otherwise `LogProof.compare` judges the whole answer
against every requested block. A match on another operator's evidence still needs the answering
upstream to name each numbered block its rows leave out, since an empty answer names no block:
its own header, read within the remaining wait, must report the evidence's hash. Another hash, a
null block, a late or failed read, or a route that cannot serve headers leaves the match served
as it is and unverified (`unnamed`). Rows in a block name its hash, so a block with a returned
row needs no such read. Evidence for a numbered block never convicts an answer on its
source's word alone when the answer names no row in that block, or names another block there.
At any height, such an answer is convicted only when one header read during the request reports
the evidence's hash. That header comes from the answering upstream, whose own block then shows
its answer wrong, or, when its route cannot be used, from the first route, as evidence reads
order them, whose known operator is neither the answering upstream's nor the evidence source's,
so a second endpoint of the source cannot convict an answer. The read gets the rest of the
answer's wait. A header naming another hash leaves the answer unverified (`sources_disagree`).
A null block from the answering upstream's own route says it has not reached the block
(`unreached`); a late, failed or unreadable header, a null block from another route, or no such
route leaves it `unconfirmed`.
A contradiction (an omitted, altered, extra or
reordered row) releases the answer and fails over like a typed head-policy rejection, within the
request's pins, deadline and send budget, and exhaustion answers
`-32000 Upstream logs contradict block evidence`, also when every upstream's own header names a
block whose logs each one left out. An
`unreached`, `unconfirmed`, `sources_disagree` or `transaction_hash_mismatch` answer is held, unreleased, and the request's other
candidates are tried within its pins, deadline and send budget. So is a `malformed_answer`: its
blocks are proven, but a row the proof cannot read cannot be shown to match them. While an
answer is held, a history refusal spends one of those sends, so a caller who already has an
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
and the walk goes on. A checked alternate replaces an `unconfirmed`, `sources_disagree` or `transaction_hash_mismatch`
hold only when its evidence is `independent`, so a provider, or another endpoint of its operator,
whose answer matches a block it invented itself never does, even when the held answer's own header
was only late. Such a replacement, and any alternate served after a header in the request named
another block, is served unverified (`sources_disagree`): the held answer's upstream was never
shown to hold the same block, and a block that hashes correctly is not shown to be on the chain.
An `unreached` hold, from a provider that is behind, gives way to the first alternate that
matches, its own evidence included. An own-evidence replacement for an `unreached` hold is served
unverified (`own_evidence`); an independently supported one can verify. The runner retains the provisional answer and its evidence, and the Engine
drives the alternate client sends through the existing retry path. If no eligible alternate
replaces the held answer, the runner serves it unverified to a live caller, so a provider that is
behind and answers `[]` is replaced when an honest one is available. A held `sources_disagree`
answer is the exception: upstreams name different blocks at one height and none of the others
settled it, so the caller gets the retryable `-32000 Upstreams disagree about this block, retry`
instead, its Outcome carries `log_dispute: true`, and `[:lasso, :rpc, :log_evidence, :dispute]`
counts it. Before that, a dispute has two sides: the original evidence, and the evidence of the
instance whose header named the other block, which is the answering upstream, or the third
route that confirmed or cross-checked for it. The first instance is kept when headers conflict
at two heights. Each alternate is judged on the original evidence first. While the dispute is
open, an alternate settles nothing unless it names its own block at every numbered height,
through its rows there or its own upstream's header: for each numbered height where it has no
row, a match included, that header is read from the alternate's own route within the remaining
wait, never from a third one. When every such header names the original evidence's hash, the
first verdict stands: a match on evidence another operator supplied is served, unverified
(`sources_disagree`), and a contradiction is refused. When one names another hash, or a row names another
block (`different_block`), the alternate is judged on the other side: every block of the
request read afresh from that instance, once per request, within the request's 500 ms, by
fetches of the request's own that read no other instance, use no cached block another instance
supplied, and leave a cached block credited to the instance that supplied it. A full match there
is served unverified as `sources_disagree`, never verified. When the alternate
supplied the second side's evidence, Lasso serves it unverified only if its returned logs also
matched the original evidence at every height and other instances supplied all of that evidence. Each side is used whole: for each numbered height, the hash
identified by the alternate's rows or its own header must match the corresponding block on the
same side used to check all returned logs, so an alternate naming a third block, or one block of
each side, is not served. When any of its headers is missing,
late, failed, or its upstream cannot serve headers, the alternate is refused, so an empty answer
from an upstream that is behind matches neither side. With no such instance, one no longer
eligible in the request's scope, or that side's reads failed or late, the dispute stands. Once
any header in a request has named another block, a match on the
alternate's own evidence alone cannot replace a held answer for the rest of that request, even one
held only as
`unconfirmed`. During a dispute, such a match that names the original evidence's block at every
height is served unverified (`sources_disagree`) when, for each height whose evidence the
alternate supplied, a verified header from a third witness names the same hash. The third
witness has a known operator key distinct from the alternate's, the evidence source's and the
conflicting side's, is a route the profile allows
whose reads have not failed lately, and is read within the request's 500 ms, both heights at
once. Another hash, or no header in time, refuses the match. A full match on original evidence
supplied entirely by other operators needs no third header and is served unverified the same way. `LassoCore.LogEvidence.on_dispute/0` holds the choice of the error;
`:serve_marked` serves the answer unverified as for any other hold. A check that could not
finish never becomes this error. The check has these limits. Two upstreams that name the same
wrong block outweigh one honest one, and two endpoints Lasso places under different operators
can still be served by one node. A bloom with some bits set can hide a log, as above, and logs a
chain keeps outside its receipts are not covered.
If the caller has gone, the runner releases the answer. Outside a hold, late, failed or unreadable evidence, a crash, or a full
node leaves the answer's bytes unchanged and unverified. `own_evidence` and `unnamed` are
matches for serving. Both leave `completeness` and `log_contents` unverified and do not themselves
start failover. A matched answer skips missing-block recovery, one of these included. Neither the check nor a gap in evidence reports to the answering upstream's breaker.
Setting `:lasso, :log_evidence` to `false` also leaves a request already running unverified
(`disabled`); its fetches finish for the cache. Each check emits `[:lasso, :rpc, :log_evidence]`
with its verdict, reason, evidence basis and wait, and each evidence read emits
`[:lasso, :rpc, :log_evidence, :read]` once, with its method and provider. The basis is
`:same_source` when any block's evidence, fetched or cached, is credited to the answering
upstream's operator or to an unknown one, `:independent` when it is all credited to other known
operators, and `:none` without evidence. `:independent` does not mean the block is canonical: two upstreams that invent the same
block vouch for each other.
The request keeps the verdict, basis and verified block hashes for client log metadata.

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
- Reports chain identity and probe health; two consecutive probe timeouts open the HTTP circuit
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

**:priority**

- Tries upstreams in their configured priority order

Each strategy has a URL preset: `/fastest`, `/balanced-fast` (alias `/latency-weighted`),
`/load-balanced` (alias `/round-robin`) and `/priority`, under both `/rpc/` and
`/rpc/profile/:profile/` (`LassoWeb.Router`).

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
  request or head poll that times out asks for an HTTP `eth_chainId` probe. Two
  consecutive probe timeouts for the same upstream instance open its HTTP circuit.

The cooldown is `recovery_timeout`, 1 second by default, plus up to 5% jitter.
Every open starts the same cooldown. Half-open admits one leased attempt at a
time, from a client request or a head poll. If each trial promptly returns a
counted failure, the provider receives about one trial per cooldown per node and
circuit. Profiles that share the upstream share the breaker. When every
candidate's circuit is open, the request is refused with the shortest remaining
cooldown; the next request after it expires makes the half-open attempt, so the
next eligible request after the cooldown can test recovery. An open that
interrupts a half-open attempt, such as a probe timeout, drops that attempt's
report as stale, and its lease gives way to the next half-open attempt. The
interrupted attempt still runs to its own deadline, so the upstream can see more
than one attempt in flight for that long, and only the newest one's report counts.

Proven pre-send HTTP connection failures, a connect timeout included, open the
circuit after three failures. While a connection-class circuit is half-open with
its lease free, the route keeps its normal priority position, so ordinary requests
can recover it even with background observations disabled. A refused connection
says nothing about how the provider behaves once connected, so a half-open trial
that connects and times out ends that priority, whatever the caller's budget, as
it did when that timeout reopened the circuit. The route then ranks like any
other half-open route, behind closed peers, until a success closes the circuit or
refused connections reopen it. An open the probe coordinator requests keeps the
mark, so gap filling still retries that provider for a backfill it refused. Rate
limits never open a circuit. Until its `Retry-After` expires, a rate-limited
provider ranks after every provider that is not rate-limited, and it still serves
when no other route remains.

A closed-state request timeout is neutral to the circuit, because it shows only
that a provider was slower than that attempt's share of one request's budget. It
asks the probe coordinator to probe the instance instead. The coordinator runs one
probe of an instance at a time and counts consecutive probe timeouts; at two it
opens the HTTP circuit, so an upstream that accepts requests and never answers
still has its circuit opened. A probe success resets only that count. Probes
never close a circuit or count toward its recovery, and no other probe outcome
reaches the breaker. Routed request outcomes drive circuit recovery, and those
include head polls and the other system requests sent through the request
pipeline.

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

On HTTP, under steady traffic with probes eligible and no prior timeout on record,
two unanswered probes can open a fully hung provider's circuit in about 10 to 12
seconds after the first request timeout. The request may already have spent its
attempt budget before asking for a probe. Probe timing has no fixed worst case.
Ordinary failure backoff can delay the next probe by up to 36 seconds, an
authentication refusal sets a 120-second backoff, and an HTTP rate limit can defer
probes until its cooldown expires. A successful request-triggered probe can also
space the next such probe up to 60 seconds from its start. A probe needs an
observation-policy reference and admission. With the default recovery timeout, the
circuit becomes eligible for another trial about a second after each open.

The coordinator's probes open only the upstream instance's HTTP circuit. If a live
WebSocket hangs while its circuit is half-open, request timeouts leave it
half-open. On a profile with no other eligible route, one leased request at a time
can wait out its attempt budget on that socket.

One successful half-open attempt closes the circuit, whatever opened it. Profiles
share the trial lease, and callers have different budgets. A trial whose budget
expires releases the lease. The first trial that succeeds closes the circuit, so a
recovered provider can serve ordinary traffic immediately after that success. The
cost falls on callers whose budget is shorter than that provider's latency: once
the circuit is closed, such a caller spends its attempt's share of the budget
there and fails unless another provider answers in time, where an open circuit
would have refused it at once. Closed-state timeouts are neutral, so those callers
do not reopen the circuit. The probe coordinator's `eth_chainId` success still
never closes a circuit, because that answer says little about whether the provider
can serve reads.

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
  out their attempt's share of the budget on it until two consecutive probe
  timeouts reopen the circuit. An upstream that keeps answering `eth_chainId`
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
delivery. Upgrades and messages both grant `{:ok, route, actor_scope}`. A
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
validated address until it closes. Finch's `pool_max_idle_time` stops a pool,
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
unchanged; a failed connect or TLS handshake still counts against the upstream.
A WebSocket connection treats the same result as a failed connection and follows
its reconnect handling.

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
- **Method filtering**: `unsupported_categories` and `unsupported_methods`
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

WebSocket batches run one item at a time in a socket-owned batch worker using the same bounded executor as HTTP.

**Batch Requests** (HTTP):

- JSON-RPC batch arrays supported (up to 50 requests per batch, configurable)
- A single provider is selected upfront for the whole batch for consistency; all items prefer that provider but can failover independently per-item
- Responses preserve request order

**Transactions**:

- `eth_sendRawTransaction` is supported. A registered send makes up to three sends to distinct upstreams, one at a time within the request deadline; a refused dispatch (a quota answer, or a `-32601` to `eth_sendRawTransaction`) does not count. With a chain `sends` route, sends go only to the providers it allows. A hash lookup decides a rejected `eth_sendRawTransaction`'s outcome. See [RPC Standards](RPC_STANDARDS.md#transaction-sends).
- Methods that need node-held keys, such as `eth_sendTransaction`, are rejected.

---

## Pure Core and Checks

### Purity

The request core lives in `lib/lasso_core/`, under the `LassoCore.` namespace, in the same
application as the OTP shell. `LassoCore.Purity` (`tools/core_purity.ex`) is a compiler
tracer, enabled in `mix.exs`, that lets a core module call only other core modules and a
fixed list of functions. Clocks, processes, ETS, persistent terms, configuration, logging,
telemetry, randomness, atom creation, term-order sorting and open protocol conversion are not
on the list, so a clock reaches the core only as an integer argument. A core module may not
call a function value, call a module known only at runtime, or dispatch on a protocol, so it
can neither call nor dispatch on its inputs. `Mix.Tasks.Compile.CorePurity` checks the compiled
modules as well, and requires each file in `lib/lasso_core/` to hold one module. A violation
fails the build; `test/lasso_core/purity_test.exs` plants each kind and checks the build
refuses it.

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
format check, the test compile with warnings as errors, a check that no compile-connected
cycle runs through `lib/lasso_core/`, Credo, the `test/lasso_core` suite and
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
