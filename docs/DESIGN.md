# Lasso Design

This is the target design for Lasso's routing engine. [`ARCHITECTURE.md`](ARCHITECTURE.md) records the code that ships today. The pull request that ships part of this design moves that part into ARCHITECTURE.md, and this file is deleted once nothing is left in it.

A pull request that changes a frozen contract below (the three laws, the four domains, the Engine's commands and events, or the host extension points) edits this file in the same pull request and says why in a short paragraph. Once a contract ships, the rule follows it into ARCHITECTURE.md.

## 1. Organizing law

**Every decision has one pure authority, and every external effect is checked against that authority right before it happens.**

| Domain | Owns |
|---|---|
| `Lasso.Fleet` | Topology, capabilities, learning, cost models, pool priority and candidate selection. |
| `Lasso.Engine` | Request execution (ranking, caching and coalescing, retries, hedging, quorum, transaction broadcast) and multi-request workflows. |
| `Lasso.Chain` | Chain state (`latest`, `safe`, `finalized`), the canonical header window, head corroboration and monotonic head floors. |
| `Lasso.Subscription` | WebSocket failover, hash-anchored backfill and reorg-safe event delivery. |

`Lasso.Outcome` and telemetry carry the single fact record that response headers, `lasso_meta`, breakers, learners, dashboards and simulation oracles all read.

## 2. Three universal laws

Every execution (unary, batched, cached, hedged, quorum, split logs, transaction broadcast or subscription) obeys these laws without exception. The target is deterministic simulation that checks them on every seed; [§7](#7-engineering-constraints) says which simulations run today.

1. **Authority and isolation.** No request or sub-request reaches an endpoint outside its authorized `(profile, audience, pin, declared_limits, live_revocation)` envelope. A strategy never widens routing config. Private-audience payloads (signed transactions, private simulations and confirmations) touch only private-relay endpoints, and credentials never cross between scopes.
2. **Bounded execution, no leaks.** Every operation ends within its deadline, attempt cap and byte cap, cancels its losing work, and releases every lease, socket and worker exactly once, across disconnects, timeouts, crashes and config reloads.
3. **Truthful execution and evidence.** Lasso never fabricates success, never strips upstream error or revert semantics, and never discards an accepted valid answer for a live authorized caller because of a late local timer. Every outcome emits accurate routing, latency and cost evidence, and cancelled hedge losers never skew rankings.

## 3. Feature contracts

Specific behaviors are opt-in contracts owned by a rule or workflow, each with its own simulation oracle, so the core loop stays small.

| Contract | Guarantee |
|---|---|
| `TxBroadcast` | Signed transactions are nonce-idempotent. Private-audience sends stay on private relays. "already known" and "nonce too low" become success only when exact submitted-hash evidence shows the transaction landed; otherwise the upstream error is returned. Unknown stateful methods default to one attempt with no hedge, fallback or redirect. |
| `Cache & Coalesce` | Identical in-flight reads under an equivalent routing envelope share one upstream call, and each caller is still authorized and limited on its own. Finalized-only cache entries require canonical finality evidence. |
| `HeadGuard` & `MissingBlock` | A monotonic head floor updated in one atomic local decision, two-node burst corroboration, and fresh-peer recovery for lagging `null` or `[]` answers. |
| `Hedge` & `Quorum` | Latency-triggered hedging to a distinct operator within a hedge budget. K-of-N distinct-operator agreement on block-hash-pinned reads, returning `:verification_failed` on disagreement in strict mode. For numeric `eth_getLogs` ranges, agreement between distinct operators is agreement about the returned logs: empty blocks have no returned hash, and equal heights can straddle a reorg. Resolving a disagreement by receipts proves only the blocks actually checked for their hashes. An unavailable comparison (the second operator late, refused, failed, unreadable or the same operator as the one that answered) is distinct from a confirmed disagreement, and a late timer alone never discards an accepted valid reply. |
| `LogSplitter` | Adaptive `eth_getLogs` range splitting with learned span caps, byte caps, per-slice provenance and cross-slice block-hash consistency. |
| `Subscription` | `newHeads` and `logs` failover with hash-anchored backfill, retractions before additions across reorgs, and explicit `:gap_unrecoverable` termination. |

## 4. The four domains

### 4.1 `Lasso.Fleet`

An **endpoint** is one logical upstream exposing one or more transport channels (`:http`, `:ws`, `:ipc`). Its identity hashes its channels, chain and credential scope, so two different credentials for the same upstream are isolated automatically. An endpoint has a tier (`:local` or `:external`), a role (`:standard`, `:sequencer` or `:private_relay`), an operator identity used for distinctness, a quota scope that can span chains, a cost model and a concurrency cap. Credentials and raw URLs stay in the transport layer and never enter Fleet state or traces.

A profile **attachment** binds an endpoint into a profile with an audience (`:public` or `:private`), declared limits, priority, weight, sharing mode, bounded labels for preference and selection, an optional `spill_when` condition (for example, primary concurrency or lag above a threshold) that keeps a costlier attachment ineligible until it triggers, and a revision number that a credential rotation or withdrawal bumps.

Health, breakers and latency are tracked per channel. Learned capabilities (log span caps, history depth, method refusals) belong to the endpoint, since they describe the node rather than the wire. A transport fault can fall back to another channel on the same endpoint; a quota fault cools every channel that shares the quota scope. When an upstream refuses a credential access to a specific chain, for example because its plan excludes that chain, only channels using that credential with that upstream on that chain enter cooldown. Two channels of one endpoint never count as two operators.

`Fleet.build/1` validates config before it is published:

1. A private attachment must reference a private-relay endpoint.
2. A profile with a private attachment rejects raw transaction broadcasts that resolve to a public attachment unless it explicitly allows them.
3. Matching `only` rules intersect, including on fallback, and an explicit pin outside them fails closed.

Config flows `Source → ConfigDoc → Fleet.build → Publisher → Reconciler`, with one source per profile, published as immutable per-scope records. A planned drain stops new work and lets in-flight work finish. A hard revoke invalidates an attachment revision immediately and is checked before every dispatch, confirmation lookup, delivery and stream emit.

**Learning.** Four pure learners feed on per-attempt evidence:

| Learner | Learns | Precedence |
|---|---|---|
| `SpanBracket` | Maximum `eth_getLogs` block range | Declared > fresh local > probe > peer; decays and revalidates |
| `HistoricalDepth` | Historical retention cutoff | Same |
| `MethodRefusal` | Unsupported methods | Same; declared refusals are final |
| `OutcomeStatistics` | Latency and failure rate per endpoint, transport and workload | Local to the node and region only; ignores cancelled hedge losers |

Declared limits always win and refuse locally before dispatch. No learned belief can remove the last candidate or widen an audience or budget. Live gates (breakers, rate limits, `Retry-After`, sync status, hedge budget, pool capacity) stay separate from capability beliefs, so a healthy node that is out of tokens is never marked incapable.

### 4.2 `Lasso.Engine`

The request core is a pure stepper with four commands and four events.

```elixir
@type cmd ::
        {:dispatch, att(), role(), Selector.route_binding(), wire_spec(), deadline_us :: integer()}
        | {:cancel, att(), reason :: :winner | :deadline | :caller | :revoked}
        | {:timer, at_us :: integer()}
        | {:finish, Outcome.t()}

@type event ::
        {:start, Request.t(), Fleet.profile_scope(), Beliefs.snapshot()}
        | {:result, att(), AttemptResult.t()}
        | :timeout
        | {:abort, :caller_gone | {:revoked, binding()}}

@spec step(t(), event(), now_us :: integer(), now_ms :: integer()) :: {t(), [cmd()]}
```

`LassoCore.Engine` ships these commands and events with a serial first-accepted policy and narrower payloads, run inline by `Lasso.RPC.RequestRunner` behind live gates; [ARCHITECTURE.md](ARCHITECTURE.md#request-engine) records it. The payload types above are the target. Hedging, quorum and fan-out run an evented loop with monitored attempts and one coalesced timer.

`LassoCore.Engine` also carries a pure `settle: {:log_quorum, settings}` policy, which the runner uses for wide numeric `eth_getLogs` ranges on chains under `verify_logs: full`. Its start carries `%{log_range: {from, to}}`. Beside the first dispatch it reserves one send beyond the lane's allowance and dispatches a `:quorum` peer that repeats the client's request. Answers carry their block digests only inside a filter check that matched, so an unchecked answer is never compared, and one that fails the check is a failed attempt. Missing-block recovery runs under quorum as it does alone, and the answer it serves is the one compared. A cancelled attempt is never compared; an original answer it restores still is. It emits `{:timer, at_us}` while it waits, and on a difference it sends one `:evidence` dispatch with a `{:log_proof, blocks}` wire spec that spends no send. The finish adds the verdict. `Engine.step/4` owns attempt IDs, pending roles, send reservations, the timer, cancellation and the only finish; `LassoCore.Engine.Quorum` keeps the held answers, the comparison and the proof results, and decides whether to wait, ask for proof or choose a reply. Whether an unresolved disagreement returns an error or serves the primary walk's answer marked is a policy setting, and an answer proven wrong is never served outside observation. In the unused Engine observation policy, an accepted primary answer waits for comparison and a primary error finishes immediately. With the node set to observe, the runner instead hands the selected result to a separate watcher and returns without waiting, and the watcher uses `Quorum` to report a verdict. When a comparison determines the client's reply, `LassoCore.Engine` owns settlement. A contradicted answer is ruled out before lag is considered, and two contradicted answers end in an error. A side whose only difference is a missing tail, and whose own provider shows it lacks the first missing block, by a fresh tracked head below it or by a null header in the proof that no fresh head or header at or above that block contradicts, is behind rather than wrong: between uncontradicted answers the longer is served when proof matched it there, marked not compared from that block, and the behind lane's answer is served when proof contradicted the peer's longer one. Proof that matched the lane on every differing block and the peer nowhere, with evidence at each height from a route with a third inferred operator key, or another operator's header naming the lane's block at every difference, backs the lane, which is then served marked not compared and unsettled: receipts from a third show the rows belong to a real block, not that it is canonical, and agreement is not proof. Nothing backs the peer, and fork evidence on its side keeps the dispute. A lane error the lane alone would return at once is returned at once. Ordinary lag can be served; a contradiction can still end the request.

The runner adopted the Engine policy instead of extending the watcher because the watcher, by design, cannot change the reply: settlement that serves a proven answer or refuses two contradicted ones has to own the finish, the send reservation and cancellation, which the Engine already does for every other request. The behind rule is in the pure policy because without it a provider that is only a few blocks behind looks like a provider that dropped logs, and the request would fail when the longer answer can be checked.

Why: a second `eth_getLogs` call can change which answer is served or end the request in a dispute error, so it takes part in settlement and belongs under one request lifecycle with one deadline and one send allowance, not beside it as evidence or in a wrapper that would have to intercept the Engine's finish. Header and receipt reads stay evidence.

`LassoCore.Engine.Split` ships the first form of the `LogSplitter` workflow on chains set to `log_ranges: split`, for numeric `eth_getLogs` ranges no provider takes whole. `LassoCore.LogSplit` plans the pieces from what the route declares and has served. `Engine.Split` is the read's root: a pure stepper that owns every piece's state, one send allowance, the caller's deadline and the only finish. It commands header reads, pieces, discards, cancels and one join of the held pieces against the newest block's hash, and takes each child's result, the join's, `:too_large`, `:caller_gone` and `:timeout` as events. Each piece is an ordinary request with one send, so it passes the checks a whole read passes; a failover is the root starting that piece again elsewhere, and a piece refused for its size is halved within the allowance. The read ends in one answer or an error, and its newest piece is read between two headers from the provider that reads it. [ARCHITECTURE.md](ARCHITECTURE.md#split-log-reads) records it.

Why a root of its own rather than one request with many dispatches: a piece answer is held, joined and checked against the newest block's hash before anything is served, so the read needs one lifecycle above its pieces, while each piece keeps the single-request pipeline (filter check, comparison, missing-block recovery, breakers) unchanged. The pieces are recorded as system requests and the client's request once, with every send counted, so a host meters one billable request and no send twice.

**Routing config versus strategy.** Routing config says who exists and who is allowed (endpoints, routes, declared limits, audience). A strategy says how to order, cache, execute and settle. Built-in URL presets ship today ([ARCHITECTURE.md](ARCHITECTURE.md#provider-selection)). Strategies add three more levels: named strategies in config addressable by URL, typed route predicates validated at build time, and code-level rules, rankers and workflows for embedders. A strategy's cache clauses match on method, call target and commitment, each with its own TTL and finalized-only option, and are compiled into the strategy revision.

**Method descriptors.** Every method, built-in or declared in config (such as a chain-specific L2 method), resolves to one descriptor: effect class, cache eligibility and block-selector shape. Admission, caching and pinned reads all read the same descriptor. Unknown methods keep single-attempt defaults, and no descriptor can bypass the private-audience fence for signed payloads.

Precedence: topology always wins, and a strategy never widens it. Strategy selection follows `route override` > URL path strategy > `route default` > profile default. `Strategy.compile/1` rejects impossible or unsafe combinations (for example, quorum on an unpinned `latest`, or a hedge without a budget), and admission forces single-attempt execution for unknown methods whatever the strategy.

Error choice has three rules. A definitive application or revert error wins, an actionable constraint error beats a generic failure, and otherwise the request returns the last upstream error or a typed local error. Settlement decides how a definitive error counts as an answer. First-accepted settlement serves it and strict quorum counts its vote. Exact-hash broadcast confirmation can still synthesize success. Upstream codes and revert data are preserved. First-accepted settlement and exact-hash confirmation ship today, and so does error choice, with one difference from these rules: when a request runs out of candidates, sends or time, a held log range-limit error or a typed head-policy rejection still ranks above a held definitive error ([ARCHITECTURE.md](ARCHITECTURE.md#request-engine)).

**Workflows** share one root context (deadline, audience, byte and send caps, and an optional shared block pin): `TxConfirm`, `LogSplitter`, `PinnedRead` (EIP-1898 pinning) and `Batch` (every item reaches exactly one terminal disposition, including cached, coalesced, split, expired and disconnected items).

### 4.3 `Lasso.Chain`

Tracks `{latest, safe, finalized}`, one bounded canonical header ring and per-endpoint lag and sync status. Head acceptance compares and updates the floor in one atomic local decision, and floor age comes from header timestamps rather than receipt time, so it holds on fast-block L2s. Two-node burst corroboration keeps one faulty node from moving the head.

### 4.4 `Lasso.Subscription`

A pure failover and reorg-replay machine that reuses the Engine for backfill reads and Chain for ancestry. A replacement upstream subscribes and buffers before backfill proves overlap. A reorg or revocation during backfill cancels stale work and either re-proves continuity or ends with `:gap_unrecoverable` or `:revoked`. Orphaned logs are retracted (`removed: true`) before replacements are added.

## 5. Outcome and telemetry

`Lasso.Outcome` is versioned and body-free, emitted at `:finish`. It carries what response headers, `lasso_meta` and a host's accounting need: operation id, batch position, method, requested and effective profile, strategy, how the answer was produced (`:upstream_success`, `:upstream_error`, `:local`, `:cached`, `:synthesized`), provider, error code and category, retries, estimated compute units and range receipts, and for an `eth_getLogs` answer the verdict of the filter check on its served reply (`:matched`, `:partial` or `:unverified`; only `:matched` means every constraint was checked on every row), never the logs themselves. An answer joined from pieces is an upstream success with no single provider; it names each piece's provider instead, and its attempts count every send the read started. Per-attempt telemetry is emitted as each attempt settles, with its role, cancel initiator and timing, so breakers react at once and cancelled hedges never skew latency.

## 6. Packages and host extension points

- **`lasso_core`**: pure Elixir libraries with no supervision, as a package of their own. The core and its purity tracer already run inside the one application ([ARCHITECTURE.md](ARCHITECTURE.md#purity)).
- **`lasso_engine`**: the OTP runtime, including shared HTTP, WebSocket and batch ingress.
- **`@lasso/core`**: a TypeScript port of the Engine, strategies and Fleet with a `viem` transport, sharing a versioned JSON rulebook and conformance fixtures with Elixir.

A host embeds `lasso_engine` through three extension points. The engine needs none of them to run standalone.

1. **`FleetSource`**: the host publishes revisioned profile and catalog snapshots and receives acknowledgements, including withdrawal and WebSocket teardown.
2. **`Hooks`**: request input and pre-dispatch admission (a typed invocation with an opaque caller scope, and upstream capacity leases the host may grant, defer or deny), plus the terminal `Outcome` and per-attempt telemetry for the host's own reporting, and a reply projection that can rewrite each client reply after its `Outcome` is fixed.
3. **`ExternalSync`**: optional off-path callbacks for durable state, such as shared learner persistence, head publication and stream storage.

No host extension point runs a durable store on the request path.

## 7. Engineering constraints

1. Requests run in their own process and read local memory. Cluster sync and durable stores stay off the request path.
2. No request is ever executed twice live for validation. Changes are validated by offline replay, staging and canaries.
3. A change to the request path is measured against a recorded baseline. The per-change reduction and word gate and the alternating CPU comparison ship today ([ARCHITECTURE.md](ARCHITECTURE.md#scriptscheck)); tail latency is measured the same way before release.
4. Verification: `scripts/check`, the request-cost gate, the Engine's serial law checks and mutation sweeps ship today ([ARCHITECTURE.md](ARCHITECTURE.md#pure-core-and-checks)). `.agents/uphill/` also scores routing quality and portability. Two seeded simulations run in CI today: 4,000 serial Engine walks over gate refusals and upstream faults, and 200 closed-loop seeds in which the learners, ranking and request budget meet method refusals, pruned history and lag. A seeded black-box differential suite over HTTP and WebSocket runs by hand. Scripted tests cover reorgs and config reloads. The closed-loop simulation can repeatedly rate-limit one provider. Neither seeded CI simulation exercises a fleet-wide rate-limit storm, hedging, WebSocket traffic, batches or transaction sends. The target is deterministic simulation that tests the three laws and every enabled feature contract against reorgs, rate-limit storms, pruned history, lag and config churn.
