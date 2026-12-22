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
      - id: "ethereum_llamarpc"
        url: "https://eth.llamarpc.com"
        ws_url: "wss://eth.llamarpc.com"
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
     └─ LassoCore.Engine.step/4 loop: failover to the next channel, and a hedge beside a slow read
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

- `{:dispatch, id, role, binding, :request, deadline_us}` sends attempt `id` as `:primary`,
  `:retry` or `:hedge`. The binding is `:next` or `{:next, action}`; the runner applies the action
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
`max_sends` (the request's dispatch limit), `hedge: :none | :budgeted`, an optional
`hedge_send` (`:within_cap` or `:spare`) and an optional `dispatched_error` (`:replay_safe`,
`:broadcast` or `:captured_broadcast`), with an empty request map in the start event. Every dispatch is a plain request, and the runner delivers the
deadline as `:timeout`; the Engine emits no timer. Any other policy or start fails its function
clause.

**Hedged reads.** The runner sends `:budgeted` for a replay-safe client read that neither a head
policy nor missing-block recovery holds; a system read, such as a header or receipt fetched beside
a client's request, never races; every other request, including transaction sends, unknown
methods and subscriptions, runs one attempt at a time. A read at a block number hedges only
for `eth_call`, `eth_getBalance`, `eth_getTransactionCount`, `eth_getCode` and
`eth_getStorageAt`: these report a missing block as a `block_not_available` error, which steers
the next send past candidates known to lag rather than holding an answer. The runner grants
these five `hedge_send: :spare`: the first hedge the Engine dispatches raises its `max_sends`
by one (`LassoCore.Budget.spare_hedge_send/1`), whether or not that hedge is sent, and the
runner sets the request's dispatch limit to the Engine's cap after every step. When every
provider lacks the block such a read makes four upstream calls where a serial read makes three.
Every other request keeps its own cap. With the spare, a race loses no answer the serial walk
would serve and serves none later, across the fleets the enumeration below covers. It can
return a definitive error later than the serial walk, up to the request deadline and never past
it: it waits for an attempt still in flight that could answer, and it walks past a definitive
error the serial walk would return. An error never waits with nothing in flight. Block and
receipt reads at a block number stay serial. `eth_getLogs` and trace and debug reads, whose
cost follows their params, never hedge at any block selector, a tag or block hash included.

When a sent attempt has a fallback candidate and a send left,
`LassoCore.Budget.hedge_after_ms/4` gives its hedge point: four times the route's recent
latency over its successful answers (`AttemptProjection.success_latency/5`), no sooner than
200 ms, or 200 ms for an unmeasured route, and none when it would not come before the attempt's
own timeout. If the attempt is still the only one in flight at its hedge point, the runner
delivers `:timeout` there and the Engine dispatches a `:hedge` to the next candidate, so at most
two attempts race. A hedge goes to another upstream instance than the attempt in flight,
whatever the transport: when the next candidate is on that instance, the hedge is refused as
`{:route, :instance_racing}`, the candidate stays next in the walk, and the request waits for
the attempt in flight. The instance in flight is the one candidate a hedge waits on rather than
pass. A retry walks the candidates the serial walk would, so it may reach the other transport
of an instance an attempt is still racing on.
`/priority` ranks an upstream's HTTP and WebSocket routes next to each other, and the default
`balanced_fast` order can, since only `load_balanced` puts distinct instances first; when the
upstream in flight has both transports and hangs, its read gets no hedge until that attempt
ends. While another attempt is in flight, the serial walk reaches the next candidate only after
that attempt ends, so a send beside it never goes past a candidate that cannot take the request
now. When the cursor finds the next candidate's circuit open, or its breaker, its upstream
request budget, the host's dispatch capacity, a stale breaker receipt or an unsent attempt
refuses the send, the candidate stays where it was and the send waits for the attempt in flight
as `{:route, :refused_beside}`, unless a hedge set aside to go back is ready, which goes first.
The cursor stops at the skip (`CandidateCursor.hold_at_skip/2`, set by `RequestPipeline.beside/2`
for a pop beside an attempt); the runner puts back a candidate refused after the pop. A returned
hedge refused this way goes back among the set-aside candidates. Each refusal waits for the next
attempt to end, so a candidate is refused at most once per attempt and the walk ends within the
send cap; each refusal still spends a candidate admission. A send with nothing else in flight
drops a refused candidate, as the serial walk does. A chain-identity rejection and a duplicate
dispatch drop the candidate in either case: one is sticky, and the other means the request
already reached that channel. So while an attempt is in flight a hedge takes no candidate out
of the walk, and with the first provider hanging and the second refused, the read gets no hedge
until the first attempt ends. A hedge can still cost an answer: by spending a provider early it
can bring the walk to a refused candidate with nothing in flight, which it drops, where the
serial walk reaches that candidate later, after it recovers.
Any other dispatch refused beside a pending attempt with a cursor action (`:demote`,
`:pass_over` or `:walk_on`) moves to the next candidate in its own role; one refused for any
other reason, such as a declared params refusal, waits for the pending attempt. A fallback
failure while the other attempt is pending sends the next candidate beside it; any other
failure waits for the pending attempt. The first accepted answer or revert finishes, so a
hedge's revert settles the request even while the first attempt could still answer. Any other
definitive error finishes at once only from an attempt sent with nothing else in flight, the one
attempt the serial walk surely reaches before the other. From a hedge, or a retry sent beside
one, it waits while the other attempt is in flight, since the serial walk might take that
attempt's answer first or a missing block might have steered it past the erroring candidate. The
held error answers at the deadline if the other attempt never ends. If that attempt fails too,
the walk goes on past the held error, where the serial walk might have returned it, because the
Engine cannot see whether a steer would have skipped that candidate. Walking on never loses an
answer, but it can spend sends the serial walk would not, within the cap, and return the error
as late as the deadline: in `[fail_slow, terminal_fast, hang]` the serial walk returns the
hedge's error at 420 ms and the hedged walk at the 1000 ms deadline, the 580 ms maximum the
enumeration below pins. The request's error is the definitive error the serial walk reaches
first: until a missing block steers the walk, sends follow the serial order, so the earliest sent
wins; after a steer, the held error stays unless a lead sent before it errs (step 2 below). A
revert still settles at once. When a request
finishes, the other attempt is stopped: an attempt sent after the winner is cancelled
as `:superseded` and leaves no routing evidence, and an attempt sent before it was overtaken
and closes as a deadline at that moment, the same evidence a cut-off attempt records. Cut
before its own deadline, it gives the breaker nothing, since another route answered first, but
asks `ProbeCoordinator` for the probe its timeout would have: a route that stopped answering
still opens its circuit when two probes time out, and a slow route that answers its probes
stays. Past its own deadline it counts as the timeout it was. An attempt whose completion was
already queued when it was stopped keeps that completion. The request's attempt ledger marks a
hedge with `role: :hedge`, records a kept completion as its success or error, and otherwise
records the loser's outcome as `:overtaken`, `:superseded` or the caller's exit.
The runner owns raced attempts itself: `RequestPipeline.start_candidate/1` starts one with
`RequestOwner.start/4`, `RequestOwner.await/3` returns whichever attempt ends first or the hedge
point, and `RequestOwner.stop/2` ends a loser. Each attempt keeps the transport task, cutoff and
evidence of `RequestOwner.execute/4`, and the runner reports each outcome with
`RequestPipeline.complete_candidate/2` as it would a direct send. Response bytes stay with the
runner unless a monitored caller took them over, and the runner releases a loser's bytes as
`:hedge_lost`. From the first race until the last raced attempt ends the runner traps exits, so
a handler shut down mid-race stops both attempts and records caller abandonment, as
`RequestOwner` does for a single attempt.

The spare send exists because a hedge spends a send the serial walk would keep. When the first
providers report the block missing, the serial walk's third send goes to the provider their
head window steers it to. The hedged walk has already spent that send on the hedge, so without
a spare it would end at the cap with an error the serial walk answers; the enumeration below
finds such fleets only among those of four or more candidates. Steering the hedge by the head
window loses more answers once slow failures are enumerated, and not hedging these reads would
give up the hedge for every pinned read a hanging provider holds.

A hedge can reach a provider before a block just produced does, where the serial walk, sending
later, would find the block there. So a hedge that reports the block missing goes back to the
walk once: the runner sets its candidate aside with the attempts it raced, and when the rest of
the walk is spent, those attempts have ended and none is in flight on its instance, sends it
again within the cap. Until then a walk with nothing else to send is refused as
`{:route, :hedge_returning}` and waits rather than end. A send-time refusal of that repeat send
beside an attempt in flight puts the candidate back among the set-aside ones. Only the runner
holds this; the Engine sees an ordinary dispatch. The send reservation refuses a second send to a channel as a
duplicate dispatch, except this one: `LassoCore.Budget.reserve_return/5` admits one repeat send
per request, to a channel a replay-safe read sent to once, counted against the same cap. The candidate goes back
at the end rather than in its serial place because a repeat send there takes the cap from a
later candidate that answers, which loses answers even when no new block arrives. With two
candidates the returned hedge loses no answer, though one can come up to 200 ms after the serial
walk's: in `[missing_slow, catchup_slow]` the serial walk answers at 800 ms and the hedged walk
at 1000. With three or more candidates it is a known limit. Modelling fleets of up to three with
a block that reaches some candidates 300 ms into the request, the hedged walk returns "block not
found" for 1,305 of the 44,355 walks the serial walk answers (93,195 in all), and 351 answer
later, by at most 200 ms. In `[missing_fast, missing_slow, catchup_slow]` the serial walk sends
to the third candidate at 420 ms, after the block reached it, and is answered at 820. The hedge
reached that candidate at 220 ms, before the block, and reports it missing at 620; asked again
then, it would answer at 1020, past the 1000 ms deadline, and within the cap no send is left for
it. Answering at 820 would take a second attempt to the instance while the hedge is still in
flight there, which the rule above that a hedge goes to another instance forbids.

Hedging exists because a read whose fast route stops answering otherwise waits out its attempt
timeout (60% of the method deadline when a fallback exists) before trying the next route, so
every read already sent there in the first moments of a hang misses a client deadline of a few
hundred milliseconds. Cutting the attempt sooner instead abandons answers that would still
arrive in time when every route is slow; a hedge keeps the first attempt and spends the same
second upstream call a cut would. The hedge point follows successful answers only because the
overtaken attempts of a route that keeps hanging record censored deadlines; a mean that counted
them would push the hedge point up with every read until hedging stopped while the route still
hung. Route evidence is kept per upstream instance, transport and method family
(`RoutingEvidence.Workload`), so a node that hangs on `eth_call` while it answers
`eth_blockNumber` keeps hedging its state reads at their own hedge point. Under `/priority` such a
node keeps its configured place, and each of its state reads is answered by the hedge.

A plain read takes two steps: `:start` dispatches the first attempt as `:primary`, or
finishes at once when the deadline has already passed, and its `{:ok, route}` result finishes
with that attempt as the answer.

The runner is inline. It calls `Engine.step/4` in the caller's process, and each attempt runs
in a task under `Lasso.Core.Request.RequestOwner.execute/4` that the runner waits on; a hedged
read starts its attempts with `RequestOwner.start/4` in the same process so two can race.
Nothing else holds the Engine state between steps.

Before each send the runner checks the live gates in order: the caller and deadline
(`RequestPipeline.caller_and_deadline/2`), a learned method refusal (which demotes the
candidate while another remains), the candidate budget (`LassoCore.Budget.admit_candidate/2`),
admission and the circuit breaker (`RequestPipeline.admit/2`), and the send reservation
(`LassoCore.Budget.reserve_dispatch/5`, or `reserve_return/5` for a returned hedge). A closed
gate comes back as
`{:result, id, {:predispatch, binding, reason, retry_after_ms}}`, and the Engine returns the
send it reserved. A route or quota refusal moves to the next candidate without spending an
attempt or recording an upstream failure; a request refusal (caller gone, deadline or budget)
ends the request. An empty cursor reports `:no_candidate`, unless a hedge set aside to go
back is still waiting on an attempt in flight. A sent
attempt whose refusal should not use up a send carries `budget_effect: :exclude` and raises
the send cap by one, up to 16: an upstream history refusal on a read of prunable history
(state, proofs, traces or logs selected by block hash, or whose lowest fixed block is below the
qualified head), a quota answer to a registered transaction send, or a `-32601` answer to
`eth_sendRawTransaction`. Logs are included because an old logs read behind three shallow
upstreams used to fail at the send cap even when an archive upstream could answer. Block and
receipt reads stay out until a case shows they need it. For `eth_getLogs`, only a recognized
execution-client pruned-history error or an exact old-block-window refusal earns an extra send
(`LassoCore.Classify.logs_history_refusal?/1`), because broad history wording also appears in
range and plan limits that an archive would not lift. A history refusal also removes that
provider's other channels from the walk, so each provider that refuses for history is asked at
most once; one provider reachable over HTTP and WebSocket would otherwise refuse twice and use
two of the cursor's channels. A state read's refusal that is also `:block_not_available` takes
the steered missing-block path, which rebuilds the remaining candidates without this exclusion.
An HTTP timeout leaves the provider's WebSocket channel eligible if the read still has send
budget. The exclusion is by provider id, while upstream identity is per
instance, so every instance configured under that provider id is skipped. Without a qualified
head, a height-based read keeps its ordinary send cap. A block-hash read still qualifies.
Learned historical depth moves shallow providers later in the walk. If every provider refuses,
an old logs read can still send once per provider ID it reaches, until its deadline expires or
the cursor's `@max_channel_candidates` limit of 10 channels runs out; only a catalog change that
rebuilds the cursor mid-read takes it further, to the 16 sends `@max_candidate_admissions`
allows. A read whose refusals are slow can run out its deadline before its candidates and answer
a deadline error rather than the last refusal. A hedged state read at a block number also raises
the cap by one at its first hedge (see Hedged reads).

**Error choice and settlement.** Settlement is first-accepted: the first success finishes
the request. The runner reports an upstream error as `{:failure, route, category, kind,
evidence}`. A failure that is not eligible for fallback, such as a non-retriable
application or revert error, finishes the request at once with its own error, except an
application error from a hedge, or a retry sent beside one, while the other attempt is in
flight (see Hedged reads). A
fallback-eligible failure is held and the next candidate is tried. When the request runs out
of candidates, sends or time, `choose_error` in the Engine picks, in order:

1. a held `eth_getLogs` range-limit error, keeping the one with the tightest range cap;
2. the definitive error a hedged read held (see Hedged reads);
3. for candidate or send exhaustion, a held typed head-policy rejection;
4. the latest held error in a definitive client or revert category (`:execution_revert`,
   `:invalid_params`, `:invalid_request`, `:parse_error`, `:client_error` or `:user_error`);
5. at the send cap, when a fallback finds no candidate, or when every sent attempt answered
   method-not-found, the last dispatched upstream error; at the send cap a replay-safe request
   clears its retry flag;
6. otherwise a typed local error: `:admission_unavailable` when nothing was sent,
   `:upstream_attempts_exhausted` when candidates ran out after a send, the deadline, or an
   upstream request budget exhaustion with the earliest retry time.

The `dispatched_error` policy changes this for transaction sends: `:broadcast` keeps the
upstream's retry flag at the send cap, and `:captured_broadcast` answers with the last
dispatched error whenever candidates or sends run out, ahead of steps 3 to 5, unless a mix of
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
Client metadata projects it as `log_check`, with `filter_match` set to the verdict and
`completeness`, `log_contents` and `canonicality` always `unverified`. A matched empty result
shows only that no returned row broke the filter, not that the range has none. The
projection names no address, topic, log or rejected attempt. When the
[reply callback](#reply-projection) replaces the answer, client metadata describes what the
client received: a replaced result is `unverified` and a replaced error has no `log_check`,
while the Outcome keeps the served reply's verdict.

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

Clients receive continuous event stream without gaps.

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
nothing. For the moving head, a route is deferred when the latest head round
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

- **:closed** → **:open**: After `failure_threshold` consecutive failures
- **:open** → **:half_open**: After `recovery_timeout`
- **:half_open** → **:closed**: On one successful half-open attempt
- **:half_open** → **:open**: On any counted failure of a half-open attempt, including a
  timeout

The cooldown is `recovery_timeout`, 1 second by default, plus up to 5% jitter. It
is the same after every open and every failed half-open attempt. Half-open admits
one attempt at a time under its lease, from a client request or a head poll, so a
provider that stays down takes about one attempt per cooldown from each breaker on
each node, and one breaker serves every profile that shares the upstream. When
every candidate's circuit is open, the request is refused with the shortest
remaining cooldown; the next request after it expires makes the half-open attempt,
so the next eligible request after the cooldown can test recovery.
An open that interrupts a half-open attempt, such as a probe timeout, drops that
attempt's report as stale, and its lease gives way to the next half-open attempt.
The interrupted attempt still runs to its own deadline, so the upstream can see
more than one attempt in flight for that long, and only the newest one's report
counts.

Proven pre-send HTTP connection failures open the circuit after three failures.
While a connection-class circuit is half-open with its lease free, the route keeps
its normal priority position, so ordinary requests can recover it even with
background observations disabled. Rate limits
never open a circuit. Until its `Retry-After` expires, a rate-limited
provider ranks after every provider that is not rate-limited, and it still serves
when no other route remains.

A closed-state request timeout is neutral to the circuit, because it shows only
that a provider was slower than that attempt's share of one request's budget. It
asks the probe coordinator to probe the instance instead. The coordinator runs one
probe of an instance at a time and counts consecutive probe timeouts; at two it
opens the HTTP circuit, so an upstream that accepts requests and never answers
leaves the route. A probe success resets only that count. Probes never close a
circuit or count toward its recovery, and no other probe outcome reaches the
breaker. Routed request outcomes drive circuit recovery, and those include head
polls and the other system requests sent through the request pipeline.

A half-open attempt's timeout counts, and reopens the circuit. The lease admits
one attempt at a time, so a neutral timeout would hand the lease straight to the
next caller, and callers would wait on the same hanging upstream one after
another. Counting it holds a hanging provider to one waiting caller per cooldown,
and every other caller gets the fast refusal. Timeouts reported outside a
half-open attempt, such as a WebSocket connection's own, stay neutral.

One successful half-open attempt closes the circuit, whatever opened it. The lease
admits one attempt at a time for every profile that shares the breaker, and
attempts come from callers with different budgets. A rule that needed two
successes in a row would let any attempt whose budget cannot fit a recovered but
slow provider reopen the circuit and start the count again, so that provider
would stay out of service for as long as short-budget callers kept arriving. One
success cannot be undone that way. The cost falls on callers whose budget is
shorter than that provider's latency: once the circuit is closed, such a caller
spends its attempt's share of the budget there and fails unless another provider
answers in time, where an open circuit would have refused it at once.
Closed-state timeouts are neutral, so those callers do not reopen the circuit. The
probe coordinator's `eth_chainId` success still never closes a circuit, because
that answer says little about whether the provider can serve reads.

System requests must still close a circuit. While a peer's circuit is closed and
not rate-limited, a half-open HTTP route ranks behind it
(`Lasso.RPC.Selection.CandidateCursor`, `LassoCore.Rank`), so client requests
reach the half-open route only when that peer fails; the exception is a
connection-class route with its lease free. Without head-poll closes, a recovered
provider would stay out of service for as long as its peer stayed healthy, and on
`/priority` the operator's first choice would not come back.

One success is a thin signal, and a provider that answers it and then misbehaves
makes the circuit flap:

- **Fails after one success.** The circuit closes and callers send it attempts
  until failures reopen it. Each time failures reopen the circuit, at least five
  server-error attempts or three connection-failure attempts have failed. Attempts
  already in flight can add further failures. When client traffic reaches the
  half-open route, the next attempt closes it again a cooldown later, so a cycle
  takes about one second; beside a healthy peer the cycle is the head poll
  interval, as below.
- **Fails reads while head polls succeed.** A head poll that finds the circuit
  half-open closes it, failed reads reopen it, and client requests skip the
  half-open route until the next poll. If each successful head poll closes the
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
    "selected_provider": { "id": "ethereum_llamarpc" }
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
- The same test runs 4,000 seeded serial walks and 4,000 seeded hedged walks through
  `Lasso.Test.EngineSimulation` and checks, on every seed, that the request finishes once by its
  deadline, every dispatch is reported or cancelled, the send count matches and stays within
  `max_sends`, or one more after a hedge under `hedge_send: :spare`, no timer is emitted, and the
  first accepted result is the answer. Hedged walks also check that at most two attempts are
  pending and a hedge starts only beside one.
- `test/lasso_core/engine_pinned_read_test.exs` enumerates every fleet of one to four candidates
  for a read at a block number, each answering, reporting the block missing, failing or
  returning a definitive error before or after the hedge point, hanging, or returning a revert or
  a missing method before it, with its head known as reached, below the block or unknown, and
  every such fleet again with each pair as the two transports of one instance. Fleets of up to
  three candidates add a first attempt cut off at 600 ms, a slow revert, a breaker refusal, a
  request budget refusal, a refusal that clears at 300 ms and a refusal that raises the cap.
  Fleets of up to two add a candidate the block reaches at 300 ms, where the hedged walk may
  answer up to 200 ms after the serial walk. It runs each fleet serially and hedged with
  the spare send, and the fleets that never steer serially and hedged within the cap, and fails
  on any answer the hedged walk loses or serves later than the serial walk (a revert counts as
  an answer), an error returned more than 580 ms after the serial walk's (the model's maximum,
  from walking past a held error, pinned against regression rather than promised), an error
  returned with nothing in flight or past the deadline, a local error after an attempt returned
  a definitive one, a definitive error from another candidate than the serial walk's when no
  missing block steered, a send past the cap and the raises refusals earned, and a hedge sent to
  an instance already in flight beside it.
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
