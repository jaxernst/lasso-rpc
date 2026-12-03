# Pure request core

The request path is being split into a pure core that decides and a thin OTP shell that
performs. The core is one machine with one entry point:

```elixir
LassoCore.Request.step(state, observation) :: {state, [command]}
```

Observations say what the shell saw, commands say what it does next, and the shell performs
the commands in order and feeds what it saw back as the next observation. The machine covers
four phases in turn: preparation; walk and selection; an attempt and its effects; finish.
Observations and commands are tagged tuples of plain data with declared types, the state is
plain data with a lease as a scalar token, and the shell never edits the state between steps.
[The replay](#the-machine-replay) checks each of those on every recorded step. Code moves; it is not rewritten. A decision
that is an expression in `request_pipeline.ex` today becomes the same expression in a pure
function with its inputs passed in.

Everything here behaves exactly as the merge base with `main`, except the entries in
[Intentional rulings](../rulings/README.md) that have been approved.

Line numbers below refer to the merge base. Paths without a directory are under
`lib/lasso/core/request/`.

## Guard rails

**Purity check.** `tools/core_purity.ex` is a compiler tracer wired in `mix.exs` and listed
as an external resource of every core module, so editing it recompiles the core. A module
under `LassoCore.` may call only the functions and arities on its allowlist: value functions
such as `Map.get/3` and `:lists.map/2`, the language's operators and guards, and the
compiler's own attribute, record and typespec helpers. Nothing on the list dispatches through
a protocol, so `Enum`, `in` over a range, string interpolation and `to_string` are out. A
function that takes a callback (`:lists.any/2`, `:lists.filter/2`, `:lists.flatmap/2`,
`:lists.map/2`, `:lists.search/2`) must be handed a `fn` literal, a capture of a local
function or a capture of an allowed function, never a value that arrives at runtime. A core
module may not reference a module outside the core, define a struct, protocol or nested
module, declare a load or compile hook, or compile to a `try`, a `receive`, a call on a
function value or a call on a module only known at runtime; the last three are found by
walking each expanded definition, so a macro cannot hide them.

The tracer sees only what the compiler traces, so a Mix compiler (`:core_purity`, after the
Elixir compiler) reads every compiled module and checks it again: placement both ways, so a
core module compiled from outside `lib/lasso_core/` fails the build and so does a module
compiled from that folder outside the core namespace, and every remote call in the core's
bytecode against the allowlist plus the calls the compiler itself emits for operators and
guards. `test/lasso_core/purity_test.exs` plants sixty-two violations, each of which must fail
to compile, and compiles modules with the tracer off to show the compiled check still catches
an effect, a misplaced core module and a misplaced non-core module.

What each core module calls outside the core, besides operators and guards, read from the
compiled modules:

| Module | Calls |
|---|---|
| `LassoCore.Budget`, `LassoCore.Leases` | `:lists.any/2`, `:lists.member/2`, `List.delete/2` |
| `LassoCore.MethodKind` | `:lists.member/2`, `:maps.values/1`, `Map.get/3`, `Base.decode16/2`, `:binary.decode_unsigned/1` |
| `LassoCore.Classify` | `:lists.any/2`, `:lists.filter/2`, `:lists.flatmap/2`, `:lists.member/2`, `:lists.uniq/1`, `Regex.compile!/2`, `Regex.match?/2`, `String.contains?/2`, `String.downcase/1`, `String.slice/3`, `String.split/2`, `String.starts_with?/2` |
| `LassoCore.Classify.Transaction` | `:lists.any/2`, `:lists.member/2`, `:lists.search/2`, `Kernel.=~/2`, `Regex.compile!/2`, `Regex.match?/2`, `String.contains?/2`, `String.downcase/1` |
| `LassoCore.Classify.RetryAfter` | `Map.get/2`, `Regex.compile!/2`, `Regex.run/2,3`, `String.downcase/1`, `String.pad_trailing/3`, `String.slice/3`, `String.trim_leading/2` |
| `LassoCore.Recovery` | `:lists.flatmap/2`, `:lists.map/2`, `:lists.member/2`, `:lists.search/2`, record accessors |
| `LassoCore.ErrorChoice`, `LassoCore.Attempt.Http`, `LassoCore.Attempt.Websocket` | `:lists.member/2` |
| `LassoCore.Request` | `Map.get/3` |
| `LassoCore.Breaker` | `Map.get/3`, `Map.fetch!/2` |
| `LassoCore.Rank` | `:lists.filter/2`, `:lists.flatmap/2`, `:lists.map/2`, `:lists.member/2`, `Map.has_key?/2`, `Map.put/3`, `:math.log/1`, `:math.pow/2` |
| `LassoCore.Eligibility` | `:lists.filter/2`, `:lists.flatmap/2`, `:lists.map/2`, `:lists.member/2`, `Map.fetch!/2` |
| `LassoCore.Confirmation` | `Map.fetch!/2` |
| `LassoCore.Analysis` | `Map.get/2,3`, `Map.has_key?/2`, `:lists.member/2` |
| `LassoCore.Attempt` | `:lists.any/2`, `:lists.search/2`, `:maps.values/1` |
| `LassoCore.Claim`, `LassoCore.Ending`, `LassoCore.Facts`, `LassoCore.Projection`, `LassoCore.Attempt.Report`, `LassoCore.Attempt.Reply`, `LassoCore.Head`, `LassoCore.Hedge` | record accessors or nothing |

The string, regular expression and binary functions are there because classification reads
upstream error text and `MethodKind` decodes signed transaction bytes. A probe that calls
them therefore compiles; the allowlist admits each by name and arity, and a call to any other
function in those modules fails.

**Trace differential.** `scripts/differential` builds each revision as its own application
under `_build/differential/`, with this checkout's test support and harness, and runs the
same harness against each build under one external driver:

```bash
scripts/differential build base <revision>
scripts/differential build branch worktree
scripts/differential manifest base base.manifest harness/test --include differential --exclude differential
scripts/differential run base base.bin harness/test --include differential
scripts/differential run branch branch.bin harness/test --include differential
scripts/differential compare --manifest base.manifest \
  --left-build "$(scripts/differential identity base)" \
  --right-build "$(scripts/differential identity branch)" \
  --summary shard.sum base.bin branch.bin
scripts/differential gate shard.sum ...
```

A build's identity is its revision and a digest of everything it was built from: the
application sources, the test support, the harness and every dependency's compiled modules.
`identity` recomputes the digest, so a build changed after it was made has no identity, and a
recording names the identity it was made from. The manifest lists the tests a recording must
hold from the test files themselves, with the configured seed range, and the comparison fails
when a test is missing, extra, or did not end as expected. A build compared with itself needs
`--self`, which measures how far a build agrees with itself.

The recorder (`test/support/differential/recorder.ex`) watches the build with Erlang call
tracing and changes none of its code. For each request, whether a client, a system caller or
the test itself sent it, it keeps:

- what the caller actually received, from the test's own HTTP or WebSocket client, or that
  the caller abandoned it;
- what the pipeline returned;
- every physical arrival at a fake upstream with its parameters and what the upstream was
  scripted to do;
- every observation writer's arguments, what the sibling marker and the local head check
  returned, every learned-knowledge decision, every committed attempt context, every
  telemetry event under `[:lasso | _]`, and every capacity lease's grant, transfer and
  release, the lease named by the order the request acquired it together with the server and
  shard that admitted it;
- one stream per process taking part in the request, each in the runtime's strictly
  monotonic order, the arrivals as their own stream, and for each lease release the number
  of the request's arrivals before it.

Values are encoded by where they sit. Inside the runtime's own records, readings of a clock
are dropped by field name, and runtime counters and opaque tokens are named by first
appearance within the request. What crosses the wire (parameters, results, bodies, raw bytes
and error data) is kept as it is: raw bytes are decoded as JSON, and only a request id and the
retry advice Lasso computes from its own clock inside error data are named. Three projections
are narrower than the value, and each has an exact check elsewhere: circuit epochs are unique
integers, so they are named per request; the clock retry advice is masked, and the leaf cases
compare it exactly; the age of an accepted head reads the wall clock, so it is dropped, and
the leaf cases compare it exactly. Any value the encoder does not know fails the recording.

Sessions within a test are matched by request identity: how the request was sent, its route,
method, parameters and options. Two runs of base differ in a few named places, base racing
with itself, and each is allowed by its own narrow pattern: which instance a head reference
names, which process releases a lease, and how many background head polls a test records.
`--self` on two base recordings measures what is left. Each differing field and each
differing ledger stream is reported on its own. Client calls no session claimed, arrivals no request sent, and values a
test records itself must match too. Each shard's summary records which tests reached each
outcome in `test/support/differential/outcomes.ex`; the gate sums trace points and outcomes
across shards and fails unless each side reached every one: recovery started, replaced and
declined, a protected head accepted and refused, claim audits served, retained and ended
locally, once-only sends classified by signed bytes, caller abandonment, WebSocket
disconnects, transaction lookups found and not found, a stale hedge sent, and each slowed
writer actually delaying a request. It prints the tests that reached each one.

Base must agree with itself before a comparison means anything. The harness draws its
unique values, fake upstream ports and request ids from per-test counters, so two runs of the
same build see the same names. Where base truly races, a patch in
`test/support/differential/orders/` forces one order in every build compared. There are five.
`socket_channel.patch` opens a socket channel from the configured provider whichever reaches
the transport registry first, the connect event or a routed lookup; otherwise the channel a
socket head read captures carries one config or the other. `instance_ports.patch` leaves a fake upstream's port out of its instance identity, since the
port is whichever its block had free. `request_draws.patch` seeds each request's random draws from the request itself, so a random
rank falls the same way in both builds; it goes once draws cross into the core as data.
`silent_upstream.patch` keeps a transport running inside an attempt owner's worker from giving
up on its own, so the owner's cutoff always stops a silent upstream. It covers the HTTP
adapter's wait (keyed on the worker's installed context, since a configured adapter may drop
its attempt options), the WebSocket send's authorization call and its timeout. Since
[ruling 5](../rulings/README.md#5-silence-through-an-attempts-allotted-window-is-one-ending)
a silent upstream ends as a deadline on base either way, but each of those waits and the
owner's timer still expire in the same millisecond, and whether the stopped request task
released its lease first depends on which is handled first.
`unreferenced_probe.patch` keeps the probe scheduler from visiting an instance that
no profile references, which happens only between the two writes that publish or retire a
profile.

The other races the self-compare found never reach the machine as two orders of one request's
observations: each changes what the shell reads before it answers the machine, or what the
recorder sees. Each is closed where it lives, one order tested, and a race that fires anyway is
a red gate.

| Race | Where it lives | Order tested |
|---|---|---|
| A worker's trace events can reach the recorder before the event of the spawn that made it | recorder | both: events of an unowned process wait until a spawn assigns them |
| The head comparison carries a round's answers forward one block per 20 ms, so a later head read's reference depends on when it lands | head comparison | the read lands 700 ms after the round's verdict, inside the span where the laggard agrees with the peer it reads |
| Head recovery copies accepted heads every 100 ms, so a read right after a reorg may see the floor before or after the copy | head recovery | every read after a head change waits 300 ms, after the copy |
| A subscription's replay after resubscribing reads the head HTTP serves, and the chain may move before or after it asks | subscription recovery | the chain moves only once the replay has asked |
| A replayed answer restores a request id carrying a runtime-wide counter, so the response's result offset shifts when the counter gains a digit | recorder | both: the offset is read as whether it points at the result |
| A latency-ranked read offers an unmeasured upstream a background hedge, and whether the hedge's latency is recorded before the next read decides where that read ranks it | selection | each latency-ranked read waits 300 ms, after its hedge finishes |
| A latency-ranked read weighs measured routes by their mean latency, and two upstreams paced 20 ms apart can trade places when their means move by noise | harness fixture | the test that ranks by latency paces its two current upstreams 100 ms apart, so the faster weighs far above the slower and the seeded draws fall one way |
| The probe scheduler's visit can fall between the two writes that publish or retire a profile, when the instance has no references and takes the default interval | probe scheduler | the visit lands outside that span |

`harness/test/support/differential_scenarios_test.exs` adds seeded scenarios (`--include
differential`, seeds from `LASSO_DIFF_SEEDS`, for example `1-2000`), sent through the public
HTTP and WebSocket endpoints: two to five upstreams with a random mix of answers, errors,
statuses, malformed bodies, slow answers and disconnects, across plain reads, calls, log
reads, unknown methods, raw and synchronous raw transactions, bundles, once-only methods,
protected head requests and numeric block reads that may need recovery, with head policy and
claim audit on or off, a caller that may abandon its request, and optionally one observation
writer slowed. The claim audit mode and method timeout a scenario sets hold until the server
reports the client's request finished; fixed scenarios pin both orders of restoring the audit
mode around an abandoning caller's closure. `differential_budget_grid_test.exs` evaluates the
budget's clock rules on a fixed grid of readings, because a real run cannot give two builds
the same clock readings.

## Laws of the core

Properties that hold of the base by construction: no client or upstream can see them differ, so
the trace differential needs no exception for them. `LassoCore.Leases` holds the capacity leases
a request owns as core state, and `test/lasso_core/laws_test.exs` checks each law over generated
runs of holds, releases, replacements, a finish and later events, next to the attempt and
dispatch forms move 12 added.

**Every owned lease is disposed of once.** At a finish, each capacity lease the request owns
and has neither released nor handed off is released once, with the reason of the path that
discarded it. A lease counts once even when two slots or commands refer to it, such as a held
original that is also the last error. A response returned to the caller or handed to the
ingress keeps its lease, and the lease's new owner and reason survive the handoff; at a finish
no owned lease is left without a destination or a release. A direct caller that outlives the
request keeps its monitored owner's cleanup, as today. The pipeline takes every lease that
reaches the request, and every release on the request path, the claim audit's and transaction
confirmation's included, through the ledger, and finishes it once the answer is final, after
confirmation. The differential records each release with its reason, so a lease the base left
held at a finish would show as a release the base never made. A path that discards a lease the
request has already released repeats the release, as base does, with one exception
([ruling 8](../rulings/README.md#8-a-locally-settled-claims-original-is-released-once)): a
claim settled as a local terminal releases its original, and the error that answers instead
then replaces the last error, which can be that same original, without
releasing it again.

Base has one place where a step could discard a response without releasing it: head policy
rejecting a success (`request_pipeline.ex:1529-1531`) while a missing-answer original is held.
No unary request reaches it. Recovery starts only without a head policy
(`null_recovery.ex:34-39`); `HeadPolicy.initialize` runs once, before the loop, and installs no
policy on the unmanaged branch (`head_policy.ex:114`); the publication guard in
`HeadPolicy.accept` applies only to protected acquisitions, whose methods and selectors cannot
satisfy missing-block recovery (`lib/lasso/core/block_publication/admission.ex:135-140`,
`missing_block.ex:59-67`). That invariant stays and is enforced on its own: a harness test pins
that no unary request reaches recovery with a head policy, and the disposal property reaches the
overlap only through an injected state.

**A finished request ignores later events.** `step` is not asked after a finish: the driver
stops at the finishing command. A finished ledger takes no hold, release, replacement or second
finish into its state, with one exception in what it emits: a discarded lease the request did
not hand off yields one release command. A lease the request handed off yields nothing; the
finished ledger already holds those leases, so it tells them apart without changing. The lease table makes disposal exactly
once: it releases a token once and ignores any later release of it
(`lib/lasso/core/transport/upstream_admission.ex:756-758, 796-799`), so a duplicate delivery or a lease
the request released before its finish costs one ignored command. The property covers
duplicate, foreign and already released receipts.

In base no caller feeds a finished request: the attempt owner closes its authorization, stops
its task, drains matched retired results and releases or monitors their capacity before it
returns (`request_owner.ex:367-379, 488-500, 577-617, 644-661`), and a retired message never
completes a new attempt.

## Extraction plan

The core lives under `lib/lasso_core/` in the `LassoCore` namespace. Each move relocates the
named expressions, keeps their text, passes the clock and every live read in as arguments,
and leaves the old call sites calling the moved function until the checkpoint that removes
them. Values become records, atoms, `{:some, x}` or `:none`, results, lists and plain maps.

### C1: leaf rules are pure

The loop keeps its shape and calls the moved functions. Every shell module keeps its exported
API and delegates to the core, so callers and arities are unchanged.

1. **Budget.** The envelope's rules (`lib/lasso/core/request/execution_envelope.ex`: `new`,
   `remaining_ms`, `admit_candidate`, `reserve_dispatch`, `release_dispatch`,
   `exclude_refused_dispatch`, `enter_fallback_phase`, `spend_extra_send`, `cap_deadline`,
   the attempt timeout and the dispatch limit) are `LassoCore.Budget`, which takes `now` on
   every call. `ExecutionEnvelope` keeps its struct and its wrappers: an omitted time is still
   read fresh on the arm whose base default read it, and the wrapper generates the nonce and
   classifies the method. The reservation reading is reused for the exact cutoff as in base,
   a carried envelope is never rebuilt, and the admission limit is a function call rather
   than a compile-time dependency.
2. **Method kinds.** The registry tables, the classifier and the whole signed-bytes walk
   (`lib/lasso/rpc/method_registry.ex:203-366`, including the signed envelope, the blob
   wrapper, nested RLP and length helpers) are `LassoCore.MethodKind`. Known filters, the
   local-only and unknown defaults, binary decoding, map recursion and the default arities
   are unchanged; `MethodRegistry` delegates.
3. **Endings.** `LassoCore.Ending` holds records for admission, attempt and request endings,
   and `LassoCore.Projection` the projection and qualification rules over them. One shell
   translator, `Lasso.RPC.ExecutionEnding.from_fact/1`, builds a record from a terminal
   struct. The structs, the versioned codec, both diagnostic encodings and every reader are
   unchanged, and a pin records the wire bytes. `ExecutionProjector` keeps its struct, its
   error for an unsupported version and its clause guards.
4. **Attempt facts.** Latency, proof of no dispatch, possible broadcast, pruned-state refusal,
   the owner error's shape and the policy-dispatched error are `LassoCore.Ending` functions.
   The pipeline passes the exact values or branch facts each one reads; result and error
   shapes are unchanged.
5. **Classification.** Value decisions only: `LassoCore.Classify` (baseline classification,
   resolution, application category, bounded messages, quota and billing wording),
   `LassoCore.Classify.RetryAfter` (retry hints from bodies, headers, payloads and WebSocket
   data) and `LassoCore.Classify.Transaction` (the raw transaction rejection rules and their
   resolution). Live capability and shared-instance reads, telemetry and logs, JSON
   extraction and `JError` construction stay in `lib/lasso/core/support/`. Every regular
   expression is listed under [constructs that do not port](#constructs-that-do-not-port).
6. **Claim and recovery.** `LassoCore.Recovery` (the missing-answer check, `missing?`, gap
   routes, the assessment and the reserve margins) and `LassoCore.Claim` (mode, eligibility,
   vendor relation, attempt kind, peer result and settlement choice). Vendor URLs and the
   vendor table stay in the shell; only bounded vendor facts cross. `NullRecovery.denial`
   stays in the shell until C2, because it reads the clock after two predicates.
7. **Error choice.** `LassoCore.ErrorChoice` chooses the ending, the code, data and retry
   policy, its origin and whether the original response bytes still belong to the winning
   error. The shell renders wording and builds `JError` from the choice.

### C2: the loop is a step function

8. **Request state.** The decision fields of `RequestContext` (`request_context.ex`) and the
   envelope become the `LassoCore.Request` state record. Measurement fields stay in the
   shell's context.
9. **The loop.** `attempt_channels` through `handle_owner_terminal`
   (`request_pipeline.ex:561-1800`), the success path (`serve_success`, `handle_success`,
   `request_pipeline.ex:1937-2170`), recovery (`request_pipeline.ex:1940-2100`), exhaustion
   (`handle_no_channels`, `request_pipeline.ex:2174-2300`) and the claim flow become
   `LassoCore.Request.step/3`. Each observation writer call in `run_owned_attempt`
   (`request_pipeline.ex:1093-1176`) becomes a command, in the same order: retire the last
   error, breaker report, probe request, attempt projection, sibling mark, knowledge record,
   shadow observation, learning observation, census, then the outcome decision.
10. **The driver.** A shell module performs commands: breaker admission, reservation,
    sending through `RequestOwner`, the writers, capacity releases and telemetry. Where the
    sampling table says "fresh sample", the driver answers with an event carrying a new
    clock reading, caller liveness and the live value.
11. **Delete the old loop** and the context fields only it used.

**As landed.** `LassoCore.Request.step/3` takes the request, an event the shell reports and
the facts read so far, and returns the request with the next command, or the fact it still
needs. It covers each attempt's verdict with its fallback, claim or retry, a served answer, a
missing-block recovery and the return of a held original; the selection's open check and the
candidate walk up to the send have since moved into the machine's single step (phase 2 under
move 16). Live reads (the clock, caller liveness, claim and range facts) are facts the rule
asks for when it reaches them, not event payloads. `Request.attempt_steps/0` lists the
writes after a send in the order above. The driver is `walk/2` in `request_pipeline.ex`: it
performs each command and answers with the next event. A command whose continuation depends
only on what the shell observed, such as a popped peer or a started claim audit, continues
without another step. Move 8 had already moved every decision field, so no context field was
left to the old loop alone; `NullRecovery.State.caller_guard` is now written and never read,
and stays because removing it changes every recorded recovery context. `finalize_error` still
asks whether the caller is open before rendering; that check becomes a pause point in move 13.
The laws of the core concern leases and events after a finish, which entered the core with
terminal selection (move 20).

### C3: attempt conclusion, pause points and one-item rules

12. **Attempt judgement.** The decisions in `request_owner.ex` (which message wins at close,
    what it proves about the send), `execution_reducer.ex` and the judgement half of
    `lib/lasso/core/transport/attempt_protocol.ex` become `LassoCore.Attempt`. The mailbox,
    timers and atomics stay in the shell.
13. **Pause points.** Admission (may shorten the deadline), qualification and exhaustion
    get typed answers that may veto, tighten or halt, never widen. A cancel command exists.
    Every ending carries the upstream's completion time. No send leaves a step whose input
    is closed or past the cutoff.
14. **One-item rules.** The transition function of `circuit_breaker.ex`, the head judgement in
    `head_policy.ex`, and candidate ordering (`CandidateCursor`, `Effects.order_with_decision`,
    `SiblingLast`) become `LassoCore.Breaker`, `LassoCore.Head` and `LassoCore.Rank`. Storage
    and concurrency keep their owners.

**Move 12 as landed.** `LassoCore.Attempt` is the attempt reducer: it stages observations
with their ordering bytes, keeps the earliest of each kind and folds them in stamp order to a
dispatch certainty and a terminal. `ExecutionReducer` keeps its struct, input validation and
raises, and calls it. The owner's judgement sits beside it: why an attempt ends before its
transport starts, what a completion settles, how a cause the transport did not report ends it,
the certainty a deadline close records and the observations a commit folds. `request_owner.ex`
keeps the mailbox, timers and the rescue around a commit. `LassoCore.Attempt.Report` holds what
a transport's report means: the terminal it names in the attempt's vocabulary, which of two
terminals stands and whether a send may start; the gate atomics stay in `attempt_protocol.ex`.

The reply judgement is in three modules. `LassoCore.Attempt.Reply` serves both transports: the
request's cutoff, whether a stamp is in time, and what a kept, refused, late or unreadable
reply reports. `LassoCore.Attempt.Http` serves the Finch adapter and the HTTP transport: how a
status reads, which bodies keep their lease, what a failed or refused send proves about
dispatch, which rejections a raw transaction broadcast commits once normalized, and the
ten-minute cap on its retry hint. `LassoCore.Attempt.Websocket` holds what a failed send
proves, what a lost reply reports and the call timeout, rounded up to whole milliseconds. The
transports keep the clock, leases, classification and error construction.

The laws above are stated over `step`, but the attempt owner still holds capacity leases and
the driver stops stepping at a finish, so neither is core state yet. `test/lasso_core/laws_test.exs`
checks the forms the core holds, on runs drawn from per-run seeds: an attempt's decision ignores
every event after it commits or closes and every event stamped at or past its deadline, and a
reserved dispatch is released at most once, with the dispatch count equal to the channels held.
The lease laws came with terminal selection (move 20), where the finish and the leases it
disposes of entered the core.

Leaf parity reaches the adapter's and both transports' private choices through bridges run
inside an attempt context, and compares exception messages with their flat maps' entries
sorted, since inspected atom keys print in each build's atom-table order. The silent-upstream
order patch anchors on lines both the base and the moved code share, so it applies to each. Each step was compared with both baselines over every harness test and seeds
1 to 2000; every difference fell in a class where the base varies between its own runs, and a
difference seen once in load-balanced deferral and in seed 925 matched the base in three runs
of each alone.

**Move 13 as landed.** The pause points answer the core in typed values that can only veto,
tighten or halt. Admission's deadline goes through `Budget.cap_deadline`, a minimum, so no
answer widens it; breaker admission and the reservation answer admitted or a typed refusal;
qualification answers `:head_decision` (`:ok`, `:error`, `:retry` or `:continue`); exhaustion
ends in `ErrorChoice.exhaustion`. The cancel command is `{:close, :caller_abandoned}`, with its
forms for a held recovery and a held original (`{:missing_closed, _}`, `:abandon_original`).
No send leaves after close or past the cutoff: a reservation is refused under the 25 ms floor,
and the attempt owner refuses a start for a caller that is gone or a shutdown already asked for
(`Attempt.abandonment/2`) and a send stamped at or past the attempt's cutoff
(`Report.send_start/3`). `finalize_error`'s caller check is `Request.error_openness/4`, which
reads openness fresh where base does, and openness answers form a closed set wherever the core
reads them.

An ending carries the attempt's I/O duration, elapsed time and censoring boundary, but not the
upstream's completion stamp. Every decision after an attempt reads a fresh sample (see the
[sampling table](#sampling-table)), so a carried stamp would have no reader. Answering those
decisions from the stamp instead would change when a request counts as past its deadline, so
that waits for a ruling.

**Move 14 as landed.** `LassoCore.Breaker` holds the breaker's transition rules: which
retriable failures count against it (a breaker shared across profiles counts only
provider-wide ones), what a success or a counted failure does in each phase, the open and
reopen delays and the jitter bound. The breaker process keeps its clock, timers, the jitter
draw over the core's bound, leases, the control ring and the snapshot, and admission's order
(deadline, open and not yet eligible, busy probe, clean closed, probation) stays with the lease
it takes. `LassoCore.Head` holds the local head judgement: which requests acquire a block, the
age limit, the retry target, the preferred recovered height and the ordered header checks. It
judges against wall-clock milliseconds, the domain block timestamps use; the floor table, its
atomic advance and the hash format check stay in the shell. `LassoCore.Rank` holds a batch's
precedence by head class and learned deferral as a named list of buckets, and sibling-last
promotion over the vendor group and band the shell reads for each item. The strategy orders
(priority and load-balanced) stay in `CandidateCursor` until selection moves, because they need
a stable sort by key the core does not have yet.

Leaf parity covers the head checks at every boundary, every precedence batch and every
sibling-last run of up to four items. The breaker has no leaf case: its transitions run inside
the process with its timers and tables, so the breaker tests and the differential cover them.

**Move 16, request analysis.** `LassoCore.Analysis` holds what a request states about blocks:
each method's block parameter position, its block facts and selector class, whether the read
needs an archival provider, its explicit historical height, its log range and its address
count. It reads hexadecimal quantities with its own exact parser, which accepts the same
inputs as base (a sign, any digit case, no bound) and nothing more, and it
takes the known head as `{:some, height}` or `:none` and the archival threshold as an integer.
`Lasso.RPC.RequestAnalysis` stays as the facade that reads both from its options with base's
default. The block selector module and the validator's public selector helpers are deleted; the
configuration schema and the provider adapters read positions and selectors from the core.

Leaf parity runs every analysis entry point over forty-six selector values at each of three
positions for nineteen methods, every pair of log-filter bounds, the trace range method and
four option sets, and the selector class of every block fact those produce.

**Move 16, preparation order.** The request machine's first phase orders a request's
preparation: a
disallowed method is refused before anything else, then the head policy is set up, the route
captured, openness checked, the payload encoded, openness checked again and a pinned provider
looked up in the captured route. The shell reads openness as part of performing a capture or a
valid encoding, and a missing pin's standing in the route as part of the lookup, so each
reading arrives in the observation that needs it. A pin the route cannot reach is refused with
`Request.pin_refusal/1`'s reason: outside a route that names its providers, reserved for the
routes that name it, or not found. The shell keeps the method table, the head policy's setup,
the capture, the encoding with its fallback encoder (bytes stay in the shell) and the lookup,
and renders each refusal. The effective timeout needs no move: the shell supplies the method
timeout, and `Budget.new/4` and `Budget.cap_deadline/2` already take the earlier of it and the
caller's deadline.

**Move 16, walk and selection.** The machine's second phase runs from a found pin to the
send. A passed override check reports whether the request names a provider, which sets the
state's `pin`; `:check_local` then asks whether a locally published block answers, and the shell reports
that it continues, served, closed or failed, with openness read after a continue or a serve.
`:select` ranks the candidates and the shell reports whether it found one, none, or none
because the cursor's routing configuration changed, which the machine records as the request's
terminal reason. Each `:pop` reports a candidate with whether its rest is a plain list, or no
candidate with whether any were passed over for their parameters. The candidate's turn is a
match on the state and that report: past its parameter limits it is admitted unchecked;
unpinned with a listed rest it is checked for a learned refusal and, if refused, so is the
rest, and it moves behind the rest unless every one of them refuses too. Admission takes the
clock in its own observation, and the reservation takes the route, the time since start and
whether a fallback channel remains, so the machine reserves the send against its own budget
and hands the shell the attempt's cutoff with `{:activate, deadline_us}`. A refused identity,
reservation or stale activation returns `:abandon_receipt` before the next command, so the
shell gives back the breaker admission where the machine says. The state's `recovering` is set
when a missing-answer recovery is admitted; with it, a walk that runs out or is bounded returns
the held original. The shell keeps the selection itself, the cursor and its captures, the
breaker, the identity check and the refusal lookups, and no longer writes the budget or the
stale reason into the request.

**Move 17, strategy orders.** `LassoCore.Rank` now holds every strategy's order on a stable
merge sort whose keys are lists of numbers compared by value: priority order (lower first,
HTTP before WebSocket), the latency order (reliable before unreliable; in each, measured routes
by an exponential race over relative weights, then stale routes shuffled), the load-balanced
order (instances, then their routes, weighed by failure rate against twice the lower median),
the hedge pool and distinct-instances-first. The random orders take a list of uniform draws
and consume it in base's order, so the shell draws exactly as many as base did: one per route
for the latency order and one per instance plus one per route for the load-balanced order. The
shell keeps the evidence reads (summaries, failure rates, connection state), the grouping of
routes by instance, whose order base takes from its map of groups, and the hedge's draw among
the pool. `:math.log/1` and `:math.pow/2` join the allowlist.

Leaf parity runs each strategy over every run of up to four routes from a pool with a repeated
instance, an alternate transport and an unidentified route, under twelve evidence and failure
rate assignments and two seeds, with the weighted permutation also run on constant draws at 0,
0.5 and 1, and compares the next draw after each call, so a changed draw count shows.

Selection's own orders come from `Rank` as well: the availability tiers by circuit state and
rate limit, the head-class groups inside each tier, a route's named providers first in its
order, and the order by provider name and transport when learned feedback is degraded. Sort
keys may hold provider names, compared byte by byte, beside numbers. Leaf parity runs the
tiering under twelve circuit and rate-limit tables with missing entries and unknown states,
and the route order under routes that are absent, empty, partial or name a provider twice.

`LassoCore.Eligibility` holds candidate listing's gates: a transport for the requested
protocol, circuit readiness (half open only when asked), rate limits by protocol when they are
excluded, archival and newHeads support, exclusions, the capability fallback that keeps every
candidate when none supports the method, and whether a ranked listing must read its deferred
gates. Each rule filters what the one before it kept, as base's pipeline did. The listing keeps
the reads behind each candidate (connection state, breaker and rate-limit gates, learned route
records) and the method capability check, and passes the filters as typed values: an absent
protocol is `:any`, the gate switches are booleans and exclusions are `:none` or a list. Leaf
parity compares the gating, the fallback and the re-gate decision with base's inline code over
candidates with every transport set and gate state, every protocol and switch, each
requirement and exclusion, in each listing mode.

`LassoCore.Request.source/4` chooses where a request's channels come from: the channel a
system request captured, a ranked selection, or a pinned provider alone or followed by a
selection that excludes it. The pipeline builds the reads behind each source. Base made the
choice in private function heads that return closures, so it has no leaf case; the suite and
the differential cover it.

**Move 18, head acquisition.** `LassoCore.Head` says what an acquiring request asks for (the
block number, or the latest block in full or as a header) and that only client requests are
protected. Publication admission asks two typed questions in base's order: the publication's
grant, and only when the publication is unmanaged, whether the request already runs under
global policy. A grant serves the published number or header locally and fetches a full
block; a refusal for an abandoned caller or an exhausted deadline closes the request, and any
other refusal or a pending publication refuses it. Whether a fetched block is the published
one (the same height compared by value, the hash once lowercased, every transaction an
object) is a core predicate. The shell keeps the grant read and the handoff wait, the
evidence, the response bytes and the block decoding. Leaf parity compares the published-block
check with base over fetched blocks at, above and below the published height, with the hash
in either case, another hash or none, full or hashed transactions and malformed results.

Head policy setup asks for the chain's configured policy only for a protected request, and
`Head.block_time/1` keeps a configured block time only when it is a positive integer. The
selection and attempt requests ask for full transactions exactly when the acquisition did.
Taking a provider's head answer is a chain of typed questions in base's order: global policy
checks the publication; otherwise a guarded request is refused while its publication changes,
and with no policy the answer passes; local policy reads the clock, then the decoded header,
checks it against the target, floor and maximum age, and only then asks the shell to advance
the floor, whose conditional write stays a service. The shell keeps the floor table, the
recovery read, the generation, the hash format check and the evidence. Leaf parity adds the
selection request under no policy, local and global policy for every acquisition shape, and
the block time through the maximum age.

**Move 19, side sends.** `LassoCore.Confirmation` holds transaction confirmation's rules: the
path a finished send takes (a hint for a send no upstream received, a lookup for any other
failed `eth_sendRawTransaction`, else nothing), the earlier sends that may have broadcast it,
the routes to ask (the one that answered last, then each possible broadcast, one per profile
and provider), whether a lookup may ask (a route, then time left, then a live caller), what an
answer says, the fold that stops at a found transaction, the verdict, and whether a hinted
error means no transaction provider was available. The shell keeps the lookups themselves,
capacity release, telemetry and the error text. Leaf parity drives the confirmation with
scripted lookups over each method, error category, dispatch count, captured route, broadcast
set and answered route, and compares the result, the routes asked in order and the lookup
telemetry.

`LassoCore.Hedge` holds the stale hedge as two machines. On the client path a finished read
claims the window only as a client read, replay safe, in a hedged family, that did not try the
route, and only then takes the claim. Detached, the hedge refuses a route with a declared
request budget, then asks for its route, the route's support for the method, for `eth_getLogs`
a known span holding the range, and valid parameters, and keeps the window only when its send
reached an upstream. The shell keeps the claim row, the route materialization, the capability
and parameter checks, the block bounds, the send and capacity release. Its checks read provider
knowledge and the head registry, so it has no leaf case: the harness covers the claim, a
refused hedge handing its window back and a sent hedge keeping it, and no harness test drives a
logs hedge, so the span rule rests on review.

**Move 20, terminal selection.** `LassoCore.ErrorChoice` says what a walk that found no channel
reports: missing archival support, a missing transport, or exhaustion, which asks for the
earliest circuit recovery only when no provider was eligible, and whether that wait is unknown,
invalid or a positive number of milliseconds with its whole seconds rounded down.
`LassoCore.Request` holds which caller guard an unchecked finish answers to (a pending claim
audit or a peer check lends its own), when the last error is kept, summarized or discarded with
its lease (an untyped error stays, a raw transaction broadcast through a captured route stays
whole when a retry starts, and an original the claim audit or null recovery holds is
summarized), and which finishes past the deadline become deadline advice. The shell keeps the error text, the recovery-time lookup and
the release itself. The no-channel path no longer reads the profile it never used. Leaf parity
covers the retirement over every reason, holder and error shape, and the no-channel message over
every reason and wait.

`LassoCore.Leases` is the request's lease ledger. A lease is held from the moment an answer
carrying it reaches the request, however many slots refer to that answer; a release names the
reason of the path that discarded it, and only the first release of a lease takes it out of the
ledger; an error that replaces another releases the old lease unless the new answer carries it;
the finish hands off the answer's lease and releases nothing, as base does: a lease still held
then stays with the request until the lease table reclaims it from the request's process. What
is exact is each lease's one effective disposal, its first release with that path's reason or
its handoff with the answer; the commands repeat a release where base repeats it, except the
locally settled claim's original (ruling 8).
The request context carries the ledger, and the shell
performs each release it emits against the lease table. The pipeline's own lease comparison at
the finish and `Capacity.discard` on the retirement path are gone; leaf parity leaves the ledger
out of compared contexts, since the leaf base has none.

### C4: gate close

15. A test-only second shell drives `step` over scripted upstreams with no branch on
    anything the core decides. Clean build from an empty `_build` with the tracer on. Zero
    unexplained differences over every harness test and at least 20,000 seeds. A list of
    constructs that do not translate directly to Gleam or JavaScript.

**C4 as landed.** `test/lasso_core/second_shell_test.exs` is a second shell written only
against the core's public functions. It interprets `LassoCore.Request.step` over a scripted
fleet: it performs each command against the script, answers each question from it, holds and
disposes of each upstream answer's lease through `LassoCore.Leases`, and decides nothing the
core decides. It walks the pipeline's named paths, the phases around the walk (head
admission's publication, the rank order of the fleet, transaction confirmation's lookups and a
hedge's claim and run) and 20,000 generated fleets. Every generated walk finishes once within a
bounded number of steps, with each lease released or handed off at most once or left held, and
the dispatch count equal to the channels sent. Between them the walks reach
the twenty-one commands the test lists, from a pop to each way a walk ends, so the checks
are not vacuous.

A test build from an empty build folder, every dependency included, compiles with the purity
tracer and the compiled-module check on and no warnings in the application; the core tests
pass in it.

The trace differential covers every harness test and seeds 1 to 20,000 with no real
difference. Seeds 1 to 2,000 ran with every harness test against two base recordings; seeds
2,001 to 20,000 ran in batches of 1,000, base against the branch. Three seeds differed once each
(1035, 2743 and 16395): on a transaction submission, a claim audit's census landed before the
next record in one run and after it in the other, in both directions. Each matched in three runs
on base and three on the branch.

**Constructs that do not translate directly.** The core is plain functions over plain data,
but these need a decision, not a transcription, in Gleam or on JavaScript:

- Floats. `Ending.latency_ms` divides microseconds by 1,000 into a float, and `LassoCore.Rank`
  uses `:math.pow` and `:math.log` for latency weights and weighted draws
  (`lib/lasso_core/rank.ex:256, 311, 321, 362`). Bit-identical results across runtimes are not
  guaranteed, so a port compares ranks, not weights, or moves the weights to integers.
- Integers wider than 53 bits. Block quantities are 64-bit (`analysis.ex`), and the raw
  transaction reader decodes hex and big-endian lengths (`method_kind.ex:253, 344`); JavaScript
  needs `BigInt` for both.
- Integer division. `div` and `rem` truncate toward zero (`budget.ex`, `breaker.ex`,
  `error_choice.ex`, `rank.ex`, `confirmation.ex`, `attempt/websocket.ex`); Gleam's `/` on
  `Int` truncates too, JavaScript's `Math.floor` does not for negatives.
- Byte strings. `byte_size`, `binary_part` and binary patterns count bytes; JavaScript strings
  count UTF-16 units, so the analysis and classification readers take bytes.
- Regular expressions. `classify.ex`, `classify/retry_after.ex` and `classify/transaction.ex`
  use PCRE patterns, including `\b`, `\A`, `\z` and case-insensitive matching. They stay as
  primitives the host provides.
- Unicode. `String.downcase` depends on the runtime's Unicode tables. `bounded_message` counts
  bytes (ruling 7).
- Records and atoms. `LassoCore.Ending` and `LassoCore.Recovery` use `Record` tuples, and
  results are tagged with atoms; both become custom types.
- Equality. Leases, confirmation evidence and request state compare maps, tuples and opaque
  tokens structurally with `==`; JavaScript needs a deep equality, and maps with tuple keys
  need a keyed encoding.

## Narrowed contracts

A wrapper keeps base's behaviour for every input a caller in this repository, a configured
adapter or callback behaving as documented, or a downstream build can send. For inputs nothing
can send, such as a map missing required keys, a callback that raises or changes its answer on
a second call, or an option of the wrong type, the branch does not preserve base's exception or
evaluation order. Each such input is listed here with both behaviours, and leaf parity's
generators stay inside the valid domain.

| Input nothing sends | Base | Branch |
|---|---|---|
| `HeadPolicy.selection_request` under a local policy for a method outside the head acquisitions, such as `eth_getBalance` with `[]` | rewrites it to `{"eth_getBlockByNumber", ["latest", false]}` | fails the acquisition match; local initialization admits only acquisition methods |
| `Admission.choose` for a system request | continues without reading profile, chain, method or params | reads them first, then continues |
| `HeadPolicy.accept` with a guarded publication refusal | refuses before reading the local policy bounds | reads the bounds, then refuses the same way |
| `RequestAnalysis.analyze` with an option term of the wrong type, such as `:invalid` | answers from the method and selector when they decide without the options | reads the options first and raises |
| A logs filter given as an `Access` struct rather than a map | read through `Access` | read with `Map.get`; JSON decoding yields plain maps |
| `ExecutionReducer` built by hand with invalid or nil observations | answers `eligible?/2` from its deadline | enumerates the observations and raises |
| `RequestOwner` preflight after the caller is already down | reads no shutdown flag | reads the shutdown flag, a process dictionary lookup, then abandons the same way |
| `RoutingPlan` listed-provider callback that raises on its second call | calls it for membership and again for the item's sort key, and raises | calls it once per item and returns the item |
| `SiblingLast.order` channel or band callbacks that change between calls | calls them again in the band, sibling, independent and refill searches | calls each once per item |
| `BalancedFast` weights whose arithmetic fails, such as `1.0e-320` | draws and weighs one key at a time, raising after the first draw | draws every uniform, then raises the same error |
| `LoadBalanced` rate callback returning a non-number for a lone route | groups it as unmeasured | raises at `rate/1`; routing rates are nil or numeric |
| A breaker report whose retriable marker is a truthy non-boolean | keeps the term | reads it as `true`; `JSONRPC.Error` builds booleans |
| `Attempt.Report.gate_observations([], %{certainty: :dispatched})` without its timestamp | raises on the missing key | returns `[]`; snapshot constructors always set it |
| `RequestContext` carried into the pipeline in base's shape, or `increment_retries/1` and `last_dispatched_attempt/1` before initialization | flat fields and an absolute envelope; retry 1 and nil | one decision record, a nested budget and `started_at_us`; the request is nil until initialization |
| The context the pipeline returns | has no lease ledger | carries `leases` with the lease structs it released and handed off |
| `BlockSelector` (`position/1`, `hash_position/1`, `extract/2`) and `MethodParamsValidator` (`eip1898_methods/0`, `eip1898_selector/1`, `quantity?/1`, `hash32?/1`) | exported | removed; their rules live in `LassoCore.Analysis`, and no reader outside the request path called them |

## Boundary of the core

Every decision group on the request path, and where it sits by the end of Gate 1. "Core"
means `step` decides it from inputs passed in. "Service" means a shell service answers a typed
question and the core decides what the answer means. "Outside" means this train does not
move it.

| Decision group | Where | Notes |
|---|---|---|
| Ingress parsing, authentication, protocol framing, batches and batch item admission | outside | the core starts from one normalized unary request: method, params, the client's JSON-RPC id, batch membership and authenticated profile and account as facts; the requested timeout, strategy, transport and override as hints |
| Preparation: method validity and overrides, request analysis (numeric, range, hash, moving and omitted selectors), the effective budget from the method timeout and the requested hints, the prepared form and its encoding fallback, route capture and narrowing | core | configuration values arrive in the normalized request; the core resolves precedence and chooses the effective timeout (move 16) |
| Publication and head acquisition: eligibility and mode, local or global rewrite, exact grant match, protected and unmanaged precedence, the fallback target rewrite, when to wait for a handoff and when it expires, the transformed output | core | the service returns facts and never a choice: the current read-side generation and epoch, the grant and its freshness, publication status, the wake reason, the floor's conditional-write outcome and row, and clocks, each reread where base rereads; the core chooses wait, serve locally, stop or send |
| Selection source: openness, pinned, captured or regular source, source failure against exhaustion, override fallback order and transport, request facts per phase | core | |
| Eligibility, filters and archive, transport and head preference, from snapshots | core | candidates arrive unranked and unfiltered, each with its catalogue version, transport and physical identity, capability, archival and head inputs; catalogue, registry head and transport registry answer as snapshots at each read point |
| Learned effects | service | the store and its expiry are a service asked keyed questions (see below); the core decides exclusion, deferral, ties and the explanation |
| Ranking: strategy order including eager against ranked strategies, weighted rank, deferral, shortlist, sibling-last, pinned and captured fallback | core | summaries and random draws cross as data, the same draws in the same order per strategy |
| Candidate walk: materialization outcome, stale against done, learned method exclusion, exhaustion reason and attribution, transport, circuit and rate tiers, refusal precedence, retry or skip, duplicates and the identity exception | core | the service reports materialization as missing, stale, unavailable or open with its versions and reason, the breaker snapshot and lease, activation facts, the identity validation result and transport and rate availability; it never returns "next candidate" |
| Breaker leases, chain identity, channel lookup and open | service | the breaker's transition function is core (move 14); the lease table is a service |
| Reply judgement: HTTP status precedence, local capacity against upstream error, partial retention, WebSocket timely match, the pre-write refusal and proof mapping, cancellation against a queued completion, the strongest dispatch proof, the usable result, the penalty and which owned response to keep | core | the transport reports typed wire facts (see below) |
| Observations: which are emitted, for which route and qualification; credential health trigger, provider feedback eligibility, shadow comparison, census, missing-block capture and classification, control signal against probe, generation rejection against accepted control | core | the policy now inside `AttemptProjection`, `ClaimAudit`, `MissingBlock` and the knowledge writers moves with move 9; storage, health arithmetic and delivery stay with their stores, and each write answers whether it committed or was stale or refused |
| Transaction confirmation: hash, route order and deduplication, captured fallback, budget and liveness per lookup, stop and refusal policy, the answer | core | another phase of the request; the shell hashes the exact encoded transaction and answers each lookup with the channel resolved or not, the saved selection, the route's time and caller liveness, and found, absent, malformed, error or timeout |
| Stale hedge: trigger, claim, route draw, deduplication key and window, budget, request, send counting and window reopening | core, two machines | see below |
| The final ending, final status and category, the winning response and its lease, its route, reason, evidence scope, canonical origin, retries and attribution, rewritten upstream ids and raw byte eligibility | core | the lease handoff to the ingress is a command |
| Wording and serialization, HTTP status and frames, detail sampling and metric presentation | outside | |
| Subscriptions and WebSocket gap filling | outside | |

Where this differs from a plain reading of the moves:

- **Learned effects are a service asked keyed questions.** Each question is keyed by scoped
  route, consent and identity, method, resource, requested range or partition, profile and
  epoch. Each answer carries the mode resolution inputs, whether a method refusal is present,
  span and depth bounds or their absence, quota state, the observation's freshness and as-of
  time, unavailable, stale or disabled, and its provenance. A shared read-side function may
  reduce stored data to these inputs if both shells use the same one and it neither ranks nor
  chooses. The applied-effect write (`lib/lasso/core/provider_knowledge/effects.ex:98-150`)
  becomes a command the core emits after it has chosen the applied order and before it builds
  the decision and makes the later quota reads; the core waits for its acknowledgement,
  because base reads again after it. A service that answered "which effects apply" would
  carry `Effects.order_with_decision` with it, and a second shell would have to copy it.
- **The transport keeps bytes, not judgement.** Parsing, id restoration and frame correlation
  stay in the transport, under one validation contract both shells share. It reports the HTTP
  status, selected bounded headers and hints, the decoded outcome, whether the JSON-RPC id
  matched, the parsed success or error or the exact invalidity, the reading, validation and
  retention times, a local refusal reason and the raw or retained lease token where there is
  one. For WebSocket it adds the connection and write acknowledgement, the matched frame with
  its receipt time, timeout or negative proof and late-frame status. It reports the old and
  the closing gate facts, a cancellation against a queued completion and the worker's
  completion stamp. It keeps the checks that stop a send after close or the reuse of
  unconsumed bytes. It does not choose status precedence, timing proof, capacity against
  upstream origin, a winner or a terminal classification.
- **The stale hedge is two machines.** The parent decides whether to ask for a hedge and makes
  the atomic claim at base's synchronous point, on the client path before the task starts
  (`stale_hedge.ex:62-73`), then starts the hedge detached and does not wait for it. It passes
  the captured route and request facts, its prior physical attempts, the method family, the
  route draw, the window and key, the expiry clock and the claim result. The hedge machine
  asks for fresh route materialization, the request-budget declaration, adapter and parameter
  limits, the current head for log bounds, its prepare time and a fresh send deadline
  (`stale_hedge.ex:113-131, 175-205`), sends with system origin, and sees physical proof and
  capacity ownership so it can count a send or reopen the window and dispose of its result.
  Its send and answer belong to no caller, so a phase of the parent would hold the parent
  open for a result it never uses; a claim inside the detached task would change concurrency
  and the winner.

**Proposed moves.** C2 and C3 stay as written; move 12 grows to the reply judgement above.
A new checkpoint, C3b, sits between C3 and C4, because each of these needs `step` and each is
large enough to gate on its own differential:

16. **Preparation**: `request_pipeline.ex:160-379`, `RequestAnalysis` and the prepare path.
17. **Selection**: the source choice (`request_pipeline.ex:385-550`), `Selection`,
    `RoutingPlan`, the filters, `CandidateListing` eligibility and the strategies, with
    snapshots and draws as inputs.
18. **Publication and head acquisition**: `head_policy.ex:50-205` and
    `lib/lasso/core/block_publication/admission.ex:13-140`, with the grant and the
    conditional write as a service.
19. **Side sends**: `transaction_confirmation.ex:43-259` as a phase and
    `stale_hedge.ex:62-204` as a detached machine.
20. **Terminal selection**: `request_pipeline.ex:2474-2739` and the error-record helpers
    (`request_pipeline.ex:1811-1934, 2278-2296`).

The second-shell test in C4 then starts from a normalized request and unranked candidates,
answers every service question from a script, and covers stale and failed sources, held
answers from the claim audit and recovery, local publication and both side sends.

## Sampling table

Every place the base reads the clock, the caller's liveness, live configuration, shared state
or randomness while deciding what one request does. The rules for every row:

- A reading is taken at the base's exact point, on the arm that reads it, in the base's order
  of reads. A branch that short-circuits before a read keeps not reading.
- "Fresh sample" means the core emits the effects before the point as commands and waits for
  an event that carries a reading taken after them.
- No reading serves two base reads, except where the base itself reuses one.
- Reads may share one event only when no effect sits between them in the base, and the event
  lists them in the base's order.

### Clock, caller and configuration

| Where | Exact point and arm | What is read, in order | Decision |
|---|---|---|---|
| `request_open`, `request_pipeline.ex:2387-2398` | each site below | caller process, then the owner's shutdown flag only if the caller lives, then the clock only if still open | per site |
| `request_pipeline.ex:215` | only on the local successful publication admission arm, after the grant, evidence and response are built | openness | fresh sample on that arm |
| `request_pipeline.ex:245`, `251` | 245 after routing capture; 251 after successful preparation sets the prepared request, before override validation | openness | two separate fresh samples |
| `request_pipeline.ex:386`, `423` | 386 after publication continuation, before selection; 423 after the first candidate is popped and materialized and `mark_selection_end` | openness | two separate fresh samples; the second comes with the materialized candidate |
| `request_pipeline.ex:562` | every loop entry, after any fallback pop, failure recording and telemetry (`request_pipeline.ex:1724-1733`) or recovery and claim setup, including a recursion with no candidate | openness | fresh sample when the loop resumes |
| `admit_candidate`, `request_pipeline.ex:632`, `668` | 632 on the bypass lane after openness and candidate tracking; 668 on the normal lane after materialization, the learned-refusal decisions and any exclusion and re-entry | clock | its own fresh sample at each; never the loop-open reading |
| Learned refusals, `request_pipeline.ex:642-659` | a list checks the current candidate first and the rest only when needed; it reads again after a recursive deferral, after an actual channel is materialized and at reservation | live method refusals | fresh answer per read; no list-wide verdict |
| Cursor materialization, `lib/lasso/core/selection/candidate_cursor.ex:455-473`, `540` | the cursor's validity check when it is first used; then, per candidate, channel acquisition, the live refusals and the catalogue generation and version check | validity, channel, live refusals, catalogue | separate answers in that order; the first validity check and the later generation check are distinct reads |
| Admission to reservation, `request_pipeline.ex:877`, `903-944`, `972`, `985`, `1016-1026` | breaker admission, then chain identity, then on success only the reservation clock, then the lazy fallback predicate | lease, identity, clock, fallback availability | one event after both admissions, clock first; the predicate is the cursor's structural backlog, or for a materialized list without an override the per-channel refusals evaluated lazily, after the clock; the exported functions' default time stays supported |
| Exact cutoff, `request_pipeline.ex:996` | after reservation | the reservation's own reading | the base reuses it; neither refreshed nor replaced by the owner's later reading |
| `run_owned_attempt`, `request_pipeline.ex:1078-1079` | after activation, before the epoch lookup, the wall clock, retirement, the peer mark, tracing and the owner start | clock, turned into the ceil-ms transport allowance | a fresh sample after activation; the absolute attempt cutoff travels separately |
| `run_owned_attempt`, `request_pipeline.ex:1081-1091` | only for a channel with a learning subject, after the allowance and before the last error is retired | adapter and epoch, then wall clock in ms | fresh answer in that order; then retirement and the peer mark, each its own ordered command, then the send |
| `record_budget_outcome`, `request_pipeline.ex:1418` | only for an upstream budget refusal, inside the commit, after the breaker, probe, projection, knowledge, shadow and learning writes, before the census | monotonic ms | fresh sample |
| `ordinary_exhaustion_error`, `request_pipeline.ex:823` | only on the all-budget-refusal branch, when that error is built, including when saved range advice later replaces it | monotonic ms | fresh sample on that branch, never combined with the reading above; both stay raw monotonic ms so their rounding matches |
| `ordinary_owner_error`, `request_pipeline.ex:1621-1634` | after commit, census and missing-block writes | sibling order, then claim mode (profile override, then the global setting only if needed), then the claim assessment only when the mode is `:on`, then log-span translation, which can read live consensus (`lib/lasso/core/providers/adapter_helpers.ex:89`, `lib/lasso/core/support/log_range_limit.ex:101-114`) | fresh answers in that order; mode and consensus are independent reads, and a peer bypasses the mode read |
| `request_pipeline.ex:1586` | after a recovery alternate fails | claim mode, override then global only if needed | its own fresh answer |
| `ClaimAudit.census`, `lib/lasso/core/support/claim_audit.ex:85-99` | at the census, earlier than and apart from the read above; a peer does not read it | claim mode, override then global only if needed | its own fresh answer |
| Census entries, `lib/lasso/core/support/claim_audit.ex:310` | at each enabled census entry | clock | fresh sample per entry |
| Learned effects, `lib/lasso/core/provider_knowledge/effects.ex:134-137` | inside the effects read during selection, only when a learned hint applies, after the entries are classified and ordered and before the decisions are captured | nothing; it writes the applied-effect observation (`AppliedEffects.record/4`) | an effect inside a read: the service performs it at that position while answering, and the core sees only the answer |
| `begin_claim_audit`, `request_pipeline.ex:1685` | only after the dispatch-cap predicate, eligibility and range translation | clock against the 25 ms floor | fresh sample |
| `ClaimAudit.finish_failure`, `lib/lasso/core/support/claim_audit.ex:245` | only when an original is held and the caller and error are not already cancelled, after the finalizer's own openness check at 2320 | clock against the deadline | a second fresh sample; the request can cross the cutoff between the two |
| `NullRecovery.denial`, `null_recovery.ex:95` | after the extra-send and dispatch-cap predicates, the capture, the missing observation, eligibility and alternate evidence | clock against 50 ms | fresh sample |
| `MissingBlock.capture`, `missing_block.ex:74-87` | after the original's writes; the cursor path uses its captured plan, otherwise the current catalogue; a recovery alternate has an empty remainder (`request_pipeline.ex:2004`) | plan or catalogue, then the live head, then a second wall reading inside `HeadSuitability.capture/6` (`lib/lasso/core/selection/head_suitability.ex:142`) after the registry call | fresh answers in that order |
| Transaction lookups, `transaction_confirmation.ex:162-208` | per lookup, after its channel resolves and any earlier lookup completed | channel, clock (`transaction_confirmation.ex:193`), then caller liveness | fresh answers per lookup |
| `request_pipeline.ex:1534-1550` | the `{:ok, result}` arm with head policy, recovery or a claim peer | caller and shutdown only | [ruling 1](../rulings/README.md#1-a-served-answer-is-not-withdrawn-because-the-writes-after-it-crossed-the-deadline), approved |
| `request_pipeline.ex:2041`, `2051` | after the recovery decline telemetry; a second guarded check through 2051 when a held error is propagated | openness | two fresh samples |
| `return_original_null`, `request_pipeline.ex:2082` | after the recovery decision telemetry and the retirement of the last error | caller, then shutdown; no clock | fresh sample without the clock |
| `request_pipeline.ex:2318-2320` | pending or peer claim errors, and the explicitly checked errors outside them: default-classified method-not-found (1505-1516), claim denial and budget cases (1681-1708) and the recovery error (2051); cancelled and abandoned branches skip it | openness | fresh sample on those arms only |
| Envelope construction, `request_context.ex:345-359` | a supplied envelope is reused under a cap; otherwise the context's integer start (possibly the ingress time) or a fresh reading | clock | as base: a carried envelope is never rebuilt, and the exported constructor keeps its fallback for an absent or invalid start and its deadline validation |
| `RequestContext.start_time`, `request_context.ex:240`, `272`, `357` | at context creation | clock or the ingress time | a decision input: it sets the deadline |
| `RequestOwner.execute`, `request_owner.ex:47-93`, `180` | start; the preflight, which may itself read the caller and the shutdown flag; the exact time after arming the cutoff; then per arm: normal completion (terminal and completion stamps), abnormal exit, cancellation and the marker arms, each with its own liveness and clock readings; the closing gate snapshot | a different set of readings per arm | shell until C3; then the judgement takes each arm's readings as ordered data, keeping the exact post-arm read |
| Other latency marks in `request_context.ex`, elapsed time at `request_pipeline.ex:2657` | throughout | clock | shell measurements; their values reach public observations (latency, elapsed, transfer times), so they stay at their points |

### Reads the core must see that the table above leaves to callees

These are made inside helper modules. Each is either an answer the shell gives at the point
shown, or a read that stays inside a shell service whose result crosses as data. None may be
taken earlier and carried.

| Area | Reads | What depends on them | How it crosses |
|---|---|---|---|
| Ingress, setup and publication | logger and plug values at ingress, at their original points; timeout configuration and the request start (`lib/lasso/config/method_policy.ex:48-55`, `request_options_builder.ex:45-70`); request id generation (`request_context.ex:237-240, 713`); publication retirement, bootstrap, scope, grant and time, each a separate observation (`lib/lasso/core/block_publication/gate.ex:98-122`); waits, rereads and handoff signals (`lib/lasso/core/block_publication/handoff.ex:13-69`); boot, wall age and a fresh guarded status at qualification (`lib/lasso/core/block_publication/admission.ex:51-62, 135-140`) | serve, wait, halt or route; boot and age also set metadata | normalized request carries configuration and ids; publication is a shell service that returns its readings as facts, and the core chooses serve, wait, stop or send |
| Head policy | mode, block time, local floor, epoch and generation, recovery state and the live head reference (`head_policy.ex:50-74, 318-326, 371-382`, `head_recovery.ex:26-33`); the head preparation read before activation (`head_policy.ex:119-139`); a guarded recheck before the result is qualified and reporting starts, the wall time before decode, generation before the floor write, the resulting row and generation again (`head_policy.ex:151-178, 275-312`) | validation, retry or rejection, success evidence | head and floor are shell services; the conditional floor write's outcome and each generation reading cross as separate facts in base order |
| Catalogue and head during selection | captured catalogue and later version checks (`request_pipeline.ex:282-293`, `lib/lasso/core/selection/selection.ex:205, 658-671, 744-768`, `lib/lasso/core/selection/candidate_cursor.ex:101, 125-203, 270-279, 540-546, 781-789`); the configuration generation read for unavailable diagnostics; registry head with cache, generation and time (`lib/lasso/core/block_sync/registry.ex:245-278`); another wall reading in the filters (`lib/lasso/core/selection/selection_filters.ex:108-140`); the fallback wall reading inside `HeadSuitability.capture/6` at each call outside `MissingBlock` that uses its default | eligible routes, archive and head preference, stale termination, evidence | snapshots answered per read point, each `capture/6` default its own sample; the core filters |
| Ranking and deferral | effect modes, time, connection liveness, scope and live failure and latency summaries (`lib/lasso/core/selection/candidate_cursor.ex:367-370, 732-789`, `lib/lasso/core/selection/strategies/load_balanced.ex:49-86, 96-116`, `lib/lasso/core/selection/strategy_context.ex:47-64`, `attempt_projection.ex:328-363`); beta and random draws for the weighted rank, including its use by load balanced, and the hedge's stale route (`lib/lasso/core/selection/strategies/balanced_fast.ex:35, 66-75, 115-123`) | route order | summaries and draws as data, see entropy below; the core ranks, with base's draw count per strategy, tie order and weighted permutation |
| Learned effects | override and global mode, learned method, span, depth and quota hints, current epoch and availability, a synchronous applied-effect observation (`lib/lasso/core/provider_knowledge/effects.ex:20-54, 84-96, 98-150, 154, 373, 431-538`); permission, epoch, tables and expiry (`lib/lasso/core/provider_knowledge.ex:98-107, 319, 419-421`, `lib/lasso/core/provider_knowledge/read_model.ex:70-75`, `lib/lasso/core/provider_knowledge/persistence.ex:13`) | route and explanation; repeat reads may differ within selection, on a deferred return and in fallback availability | answered per keyed question, never cached across reads; the applied-effect write is an acknowledged command after the core chooses the applied order and before the decision and the later quota reads |
| Materialization, admission and breaker | cached channel, cleanup generation, socket connection, circuit, rate and cooldown time, and the current projection state where it governs eligibility (`lib/lasso/core/selection/candidate_cursor.ex:561-647, 692-699`, `lib/lasso/providers/candidate_listing.ex:335-449`, `lib/lasso/providers/instance_state.ex:182-296`, `lib/lasso/core/support/circuit_breaker/snapshot.ex:41-47`, `lib/lasso/core/transport/registry.ex:207-271`); catalogue and configuration generations, table presence, owner liveness and cache reads for exhaustion diagnostics (`lib/lasso/core/selection/exhaustion.ex:54-105, 136, 219-257`); admission time, leases and identity (`request_pipeline.ex:877, 943, 1049`, `lib/lasso/providers/chain_identity.ex:71-78`, `lib/lasso/core/support/circuit_breaker.ex:189-245, 677-707`); breaker generation before the report (1893-1900) and in its application (1171, 1459); transition time (1632, 1701) and backoff jitter (1785); exhaustion advice from a fresh clock and circuit rows (`lib/lasso/providers/candidate_listing.ex:210-237`, from `request_pipeline.ex:2179-2184, 2812-2821`) | admission, recovery advice, state, telemetry | leases and identity are shell services; generations, times and jitter cross in their answers |
| Transport and owner | shutdown dictionary, trap-exit state, caller and task liveness, ordered timestamps (`request_owner.ex:44-151, 170, 250, 275, 592, 624-626`); context, deadline, owner liveness, clock and gate timestamps (`lib/lasso/core/transport/attempt_protocol.ex:78-477`); the configured adapter (`lib/lasso/core/transport/http/client.ex:171-172`); tracker readiness, proof and time around pool, lease, budget and send (`lib/lasso/core/transport/http/adapters/finch.ex:135-273, 402`, `lib/lasso/core/transport/http/dispatch_tracker.ex:27-245`); liveness, ids, write and deadline checks and correlation (`lib/lasso/core/transport/websocket/websocket.ex:86-670`, `lib/lasso/core/transport/websocket/connection.ex:589-2519`, `lib/lasso/core/transport/websocket/handler.ex:23-116`) | proof, eligibility, error, releases | the physical send checks stay in the transport; the attempt judge gets the ordered observations and the gate result, with each interval explicit: HTTP I/O start, receive, validation and commit times; WebSocket authorization, matching frame receipt, lease and retention and the posted completion; the closing gate recheck against a queued result. Each event says which of these has happened and which comes after the next effect |
| Between outcome writers | live capabilities, sharing and instance references inside classification (`lib/lasso/core/support/error_classifier.ex:121-125, 207-227`); clock and route generation before control (`attempt_projection.ex:81-89, 114-135`); catalogue and cached and transport heads after projection, before the sibling and evidence choice (`lib/lasso/core/provider_knowledge/constraint.ex:44-57, 158-183`); an epoch fallback (`lib/lasso/core/provider_knowledge.ex:59-73`); wall time for observation and dispatch freshness (`lib/lasso/core/provider_knowledge/evidence.ex:133-138, 246-261`); dispatch and accepted-result observation clocks (`lib/lasso/core/block_sync/client_observation.ex:27-40, 62-110`) | recorded attribution and later branches | each is an answer to the writer command that needs it, in writer order, including the assisted live consensus read and its second sample where base takes one; the telemetry and transport effects before the outcome are never folded into a snapshot taken after it |
| After the last route and side requests | live lookup channels, remaining budget and caller per lookup (`transaction_confirmation.ex:162-208`); for the stale hedge, a live candidate, deduplication and expiry tables and the claim clock on the parent's path (`stale_hedge.ex:62-83`), then in the hedge its method policy lookup (`stale_hedge.ex:113`), its own prepare and fresh dispatch deadline samples, the guarded log limit and head reads, and the attempt, deduplication and reopen reads (`stale_hedge.ex:118-132, 165-204`); final elapsed time, aggregation and detail buckets and publication quota (`missing_block.ex:205-210`, `request_projection.ex:115, 190-197, 833-865`) | the lookup and the hedge cause sends; the rest is observation choice and measurement | lookups as a core phase with fresh answers; the hedge as its own machine, its claim and launch at the parent's original point; detail sampling, aggregation buckets and publication quota stay local observations |

### Entropy

Every random draw is made by the shell and crosses as data in the answer that needs it, with
the same number of draws in the same order as the base: the weighted rank's draws, the stale
hedge's route draw, the breaker's backoff jitter, request ids and the execution nonce. The
core computes the choice from the draws. A shell that ranks the routes itself and passes the
ranked list keeps neither the boundary nor the number of draws.

### Outcome writer order

Move 9 emits the writes after a send as commands in the base's order
(`request_pipeline.ex:1093-1177, 1336-1388, 1461-1467`):

1. retire the last error (`:retry_started`) and mark the claim peer;
2. the send, through the owner, inside tracing and the client observation wrapper;
3. retire the last error again (`:retry_dispatched`) when a routed raw send's error is held and
   the send may have left;
4. head qualification of a successful response (`HeadPolicy.accept`), then the projection's
   qualification;
5. the breaker report;
6. the probe request;
7. the attempt projection;
8. the knowledge options (catalogue and head reads), merged with the learning epoch;
9. the sibling mark;
10. the knowledge record;
11. the shadow observation;
12. the learning observation;
13. the commit: credential success for a successful response, the strongest dispatch
    certainty, the envelope release or exclusion (with the pruned-state reads), the terminal
    attempt, the possible-broadcast mark and the budget outcome (its ms reading);
14. the census;
15. the missing-block candidate check, capture and observation;
16. the outcome decision.

## Constructs that do not port

The start of the list for Gleam and JavaScript; it is complete at C4. Each needs an explicit
representation or paired fixtures on both targets.

- **Regular expressions.** In `LassoCore.Classify` (moved from
  `lib/lasso/core/support/error_classification.ex:133, 504, 512-515, 780`): word boundaries,
  punctuation splitting, negation and ranges. In `LassoCore.Classify.RetryAfter` (from
  `error_normalizer.ex:717, 746, 766, 781`): absolute anchors, capture lists, optional groups,
  case-insensitive timing messages. In `LassoCore.Classify.Transaction` (from
  `transaction_outcome.ex:139, 362`): word boundaries. Still in the shell:
  `error_classifier.ex:240-241` (fingerprinting) and `head_policy.ex:251` (an anchored hash).
  Absolute end, case, Unicode word and digit classes and a missing capture must behave the
  same; a JavaScript `$` matches before a final newline.
- **Integer arithmetic and clock domains.** Truncating division in the budget, the
  allocation and recovery margins, floor-division ceilings (`request_pipeline.ex:1079`,
  `request_owner.ex:564`), the WebSocket ceiling and the HTTP adapter's rounding, breaker time
  and jitter, retry hint seconds and the load-balanced median index. Raw monotonic times are
  negative on the BEAM; absolute and relative timers differ; millisecond quantization happens
  in several independent places. JavaScript bitwise operators truncate to 32 bits.
- **Large integers.** Execution facts accept 64-bit values beyond 2^53; the attempt protocol
  uses an int64 sentinel in atomics, which stays at the shell boundary; RLP lengths in the
  signed-bytes walk can exceed JavaScript's exact range before the item is rejected; block
  quantities are unbounded.
- **Terms, maps and ordering.** The reducer breaks ties by term order including encoded bytes;
  event ids are integers or strings; effect ordering, the cursor and sibling-last depend on
  stable ties and original positions; recovery and missing-block checks iterate maps with
  tuple keys; the budget deduplicates by tuple keys; the error choice relies on `nil`,
  `||`, loose numeric equality and shape guards; the method walk recurses through mixed maps,
  lists and binaries. `nil` inside JSON data is distinct from an absent option.
- **Hashing and tags.** Bounded identifiers use SHA-256 and URL-safe base64; fingerprints use
  SHA-256; transaction hashes use Keccak-256 over the original RLP; the nonce encodes a
  reference and stays a shell input; detail sampling uses `:erlang.phash2` and stays in the
  shell. No data becomes an atom in the core; the codec maps closed lists to fixed atoms.
- **Floats and entropy.** Latency is a float or the integer 0; retry hints truncate
  fractional seconds; the weighted rank uses float ratios, powers, logarithms and a random
  floor; the load-balanced weights and the moving averages are floats; breaker backoff floors
  and draws jitter. Both targets get the same draws and pinned order on ties and near ties.
- **Binary and exception semantics.** The signed-bytes walk, the transaction hash, quantity
  parsing and retry-header parsing use byte patterns, prefixes, variable-length slices, hex
  decoding and structural limits; the walk recurses as deep as the params. Guarded
  constructors and rescue paths become explicit results or stay shell behaviour. JSON and
  the term format stay at the shell boundary.

## The machine replay

The recorder keeps each session's calls of `LassoCore.Request.step/2` in order, raw, apart from
the ledger the differential compares. `scripts/differential replay TRACE` runs every recorded
step again through this checkout's machine and fails on a step that returns anything else, on a
state other than the one the previous step returned, on an observation or command outside the
declared `observation` and `command` types (checked against the compiled typespecs, which may
use only atoms, integers, binaries, tuples, lists, maps, unions and named types of those), and
on a state holding a process, port, reference, function or struct.

Each phase reports three progress numbers: branches left in the request driver
(`Lasso.RPC.RequestPipeline`: clauses of each `case`, `receive` and `if`, and each function
clause after a function's first), distinct core functions the shell calls directly, both read
from the compiled modules by `scripts/core_progress.exs`, and exact reductions and heap words
reclaimed per request for a read and a three-send failover, the middle of five count-mode
trials, which must not rise against the previous phase. Base `cba13f54a` measures 20,262 and
29,189 a read and 44,696 and 74,077 a failover.

| Phase | Driver branches (dispatch clauses) | Direct core calls | Read: reductions, words reclaimed | Failover: reductions, words reclaimed |
|---|---|---|---|---|
| Before the machine (`3e6fc92fb`) | 2,165 (0) | 200 | 22,004, 28,666 | 49,658, 80,184 |
| 1. Preparation | 2,161 (9) | 200 | 22,029, 30,427 | 49,311, 87,258 |
| 2. Walk and selection | 2,113 (51) | 200 | 21,514, 30,808 | 47,799, 82,570 |

Phase 1 against the head before it in one run: reductions fell 0.4% on a read and 0.6% on a
failover, and the traced heap the request path allocates moved by 24 bytes in the core and -187
in the shell on a read, with minor collections unchanged; reclaimed words still rose 4.8% and
8.8%, the failover's rise attributed to the projection lane and other background loops.

Phase 2 lowered reductions on both paths and reclaimed words on a failover; a read's reclaimed
words rose 1.3% against phase 1.

Moving the attempt records into the machine left reductions flat against the head before it
(-0.1% on a read, +0.2% on a failover, five trials each); reclaimed words fell 6.0% on a read
and rose 10.6% on a failover.

The shell no longer edits the request between steps. The machine records each attempt, counts
the retries and the repeated error categories, and classifies the error from the attempt's raw
report on every path: recovery, plain fallback, a policy retry, a claimed peer and an
alternate. It also spends the extra send when it claims a peer; `ClaimAudit.start/4` only
opens the audit.

## What the scored runs reach

`Lasso.Test.Differential.Reach` expands the machine's declared `observation` and `command`
types into constructors: each alternative with every position whose type is a finite set of
atoms fixed to one of them. The scored runs must reach every constructor. Those no scored
scenario reaches are listed in `test/support/differential/vector_only.exs`, grouped by that
reason. Each listed one must be reached by a step vector, and the check fails once a scored run
reaches it, so a scenario added for a constructor retires its entry. Today the types have 201
constructors and 59 are listed.

Two combinations base cannot produce are kept out of the types instead:

- **A transport timeout is indeterminate.** After ruling 5 a timeout never proves a send
  unsent: a failure before dispatch, on either transport, is a predispatch failure. A send
  already dispatched times out only at or after its cutoff: Finch's receive and request
  timeouts are the remaining time plus one second, the task wait runs to the deadline, a late
  reply is judged against the attempt cutoff, and the WebSocket timer uses the owner's cutoff.
  The owner judges a completion stamped at or after the cutoff a deadline
  (`request_owner.ex:178-195`), which ends `Deadline`, not a timed-out transport failure. What
  times out before the cutoff is a connect or a started send that cannot prove dispatch.
- **A settled claim peer is held.** Base reads the caller before serving whenever a head
  policy, a null recovery or a claim peer holds the request (`549f3e034:request_pipeline.ex:1534-1536`),
  and the shell's held flag is the same disjunction.

## Mutants of the machine

`scripts/mutation/mutate.exs lib/lasso_core/request.ex` compiles `lib/lasso_core` in memory,
edits one node of the machine's source at a time (literals, comparisons, clause deletions and
swaps, map-update fields, command lists and their order, clock arguments) and runs the pure core
tests against each mutant, without starting Lasso. Those tests are the exact step vectors
(`request_step_test.exs`, every expected value sourced from base by file and line), the
boundary vectors (`step_vectors_test.exs`), exact tests of the functions the shell still calls
outside `step/2` (`request_surface_test.exs`), the laws and the second shell.

The phase gate runs it with `--expect scripts/mutation/request.tsv`: every mutant must be killed
unless that list names it as surviving with its reason, and the two controls it names, a refused
method marked as recovering and admission one microsecond early, must be killed. The four listed
survivors are equivalent: two swapped `error_openness` clauses that return the same value
without reading facts, and three edits to the certainty ranks that keep their strict order.
At `request.ex` today 921 of 925 compiling mutants are killed.

## Observation producers

An observation is one of two things. A reading: a clock, whether a process is alive, a row or
rows from a table, a configuration value, or an effect's result. Or the verdict of a shared
service that must decide atomically across requests: breaker admission, receipt activation,
the capacity lease, the owner's send authorization and the publication handoff wait. Anything
else is a judgement the shell made before the machine saw it, and belongs in the machine. Plain
sensor reads may be taken together in one observation; reads of state other requests change
keep base's order and count, each as its own command. `scripts/core_progress.exs` counts the
judgement rows below as the fourth progress number.

| Observation | Producer | Kind | Why |
|---|---|---|---|
| `{:method, :allowed, method}`, `{:method, :disallowed}` | `observe_method/1` | judgement | the shell applies the method policy |
| `:head_initialized` | `HeadPolicy.initialize/1` | judgement | the head policy's eligibility, mode, floor and generation are chosen in the helper |
| `{:route_captured, openness}` | `request_openness/2` | judgement | caller, shutdown and clock are folded into open or closed |
| `{:payload, :ok, openness}`, `{:payload, :invalid}` | `PreparedRequest.new/2`, `request_openness/2` | judgement | validation and the encoder fallback run in the shell, and openness is folded |
| `{:override, :ok, pin}`, `{:override, :missing, scope}` | `pin/1`, `pin_scope/3` | judgement | the shell decides the pin and the scope of a missing provider |
| `{:local, outcome, openness}`, `{:local, :error}` | `Admission.choose/1`, `Handoff` | judgement | the handoff wait is a service verdict; serving or continuing is not |
| `{:selected, found, openness}` | `select/4` | judgement | ranking, cursor, gates and exclusions reduce to some, none or stale |
| `{:next, openness}` | `next/1` | judgement | openness is folded |
| `{:popped, rest}`, `{:popped_none, passed_over, ending}` | `pop/1` | judgement | the cursor chooses the next eligible candidate |
| `{:refused, refused}` | `learned_method_refused?/2` | judgement | workload, evidence and mode reduce to a boolean |
| `{:rest_refused, refused}` | `learned_method_refused?/2` over the rest | judgement | quantifies over the remaining candidates |
| `{:admission_clock, now_us}` | `RequestContext.since_start_us/1` | reading | |
| `{:params, verdict}` | `AdapterFilter.validate_params/3` | judgement | limits, span and depth are applied in the shell |
| `{:breaker, verdict}` | `CircuitBreaker` admission | service | breaker admission; `:unidentified` is the shell's instance guard |
| `{:identity, verdict}` | `check_chain_identity/2` | judgement | the diagnostic and WebSocket exemptions apply before the quarantine row |
| `{:reservation, route, now_us, fallback}` | `fallback_channel_available?/2` | judgement | the clock is a reading; whether a fallback remains is not |
| `{:activated, activation}` | `CircuitBreaker` receipt activation | service | receipt activation |
| `{:attempted, ...}` | `observe_attempt/3` | judgement | the ending is the owner's result and the route and raw error are readings; fallback eligibility and the held error are shell verdicts |
| `{:qualified, disposition}`, `{:qualified, :retry, error}` | `HeadPolicy.accept/3` | judgement | the head policy judges the answer |
| `{:projected, effect}` | `ExecutionProjector.qualify/2` | judgement | the projection decides the breaker effect |
| `{:siblings_marked, groups}` | `SiblingLast.mark/4` | judgement | the writer decides which vendor groups refused |
| `{:commit_facts, historical, refusal}` | `historical_state_read?/1`, `observe_refusal/2` | judgement | the shell classifies the read and the refusal |
| `{:pruned, pruned}` | `Constraint.pruned_state?/1` | judgement | the shell classifies the error |
| `{:rejection, rejection}` | `rejection/1` | judgement | the shell classifies the error |
| `{:settled, held, claim_peer}` | `perform(:check_missing)` | judgement | reads holders the shell keeps for the machine; a claim peer is always held |
| `{:caller, open}` | `caller_open?/1` | reading | |
| `:rest_ordered` | `order_siblings/2` | judgement | the shell orders the rest |
| `{:claim_mode, mode}` | `ClaimAudit.mode/1` | reading | |
| `{:claim_assessment, assessment}` | `ClaimAudit.assess/2` | judgement | the shell assesses the claim |
| `{:range, translation}` | `LogRangeLimit` translation | judgement | the shell translates the range error |
| `{:upstream_limit, limited}` | `LogRangeLimit.upstream_limit?/1` | judgement | the shell classifies the limit |
| `{:clock, purpose, now_us}` | `RequestContext.since_start_us/1` | reading | |
| `{:peer, found}` | `perform(:find_peer)` | reading | the next channel of the rest, if any |
| `{:null_result, null}` | `Success.null_result?/1` | reading | the answer's result is null |
| `{:mixed_not_found, mixed}` | `mixed_method_not_found?/2` | judgement | the shell reads the attempt history |
| `{:missing, assessment}` | `NullRecovery.assess/4` | judgement | `LassoCore.Recovery.assess/1` decides, fed by a fact loop |
| `{:missing_declined, openness}` | `request_openness/2` | judgement | openness is folded |
| `{:original_held, open}` | `caller_open?/1` | reading | |
| `:fallback_none` | `fall_back/3` | judgement | the shell finds no candidate left |

## Differential evidence before C2

Each comparison names the commit or worktree each recording was built from and how many trace
points and scenario minimums each run reached, so a run that recorded nothing, or two
recordings of one build, cannot pass for agreement.

**What a run reaches.** Each run on an idle machine passes 2170 tests (45 of them send no
client request) and records 6862 client sessions, among them 503 with the caller gone, 939
with a missing-answer recovery, 260 once-only sends classified by signed bytes, 17 claim-peer
settlements, 18 head-policy requests, 9 WebSocket disconnects, 330 background arrivals, and
19, 76 and 4 requests delayed by a slowed capacity, census and decision writer.

**Base agrees with itself.** Two idle base runs differ in 2 sessions: a head reference among
peers at one height, and where one small-budget request's second attempt worker records its
capacity acquire. Both are in the table below.

**Base against the C1 head and against move 8.** Every test passes in every build. The C1
head, run with three upstream ports held by another process, differs from base in 9 sessions:
7 head references among peers at one height, one background `eth_chainId` arrival that base
also records in some runs, and one send cutoff race lease release. The move 8 worktree, on
free ports, differs from either base run in 9: 7 head references among peers at one height,
the small-budget acquire above (against one base run), and one send cutoff race lease release.

**Leaf parity.** `scripts/leaf-parity` calls every exported function of the C1 shell modules
on the merge base and on the branch with the same 68810 inputs across 113 functions. None
differ, none was removed, and every export is covered.

**Tests base varies on.** Under load, or across many base runs, these tests record
differently from run to run. Each has a plan, so C2 is compared on all of them:

| Tests | Why base varies | Plan |
|---|---|---|
| Head freshness (12), head poll quota backoff (1) | background head polls run until a condition holds, so the number of identical polls varies | compare the requests each test makes and the observations after it settles; background poll sends are counted as present or absent per upstream, not by number |
| Load-balanced deferral (2), fastest unproven share (1) | random rank | seed each request's draws from the harness; with draws crossing as data at move 17, base and branch take the same draws in the same order, and a different count is a difference |
| Send cutoff race (3) | they sweep offsets around a cutoff on purpose | compare the test's own asserted outcomes, the far offsets, and the at-most-once property for every offset |
| Send policy (4), missing-block recovery (1), request budget (1) | deadline timing and the silent-upstream race | rerun three base recordings after the silent-upstream change is merged; any test still unstable is a named race with its own plan |
| Probe rate limit (2) | the probe scheduler's tick | outside the request path; compare only the client requests in them |
| Small-budget idle (1) | a second attempt worker's capacity acquire is recorded in its own stream in some runs | compare the leases each request holds and releases, not which stream records the acquire |
| Head reference among peers at one height: missing-block recovery (2), depth declarations (1), retry decision (1), head freshness (1) | the latest observation is the reference, read in whole milliseconds, so peers polled within a millisecond of each other swap from run to run | the reference's height and transport must agree; the peer chosen at that height is checked against base's own runs |

**The silent-upstream projection.** It goes once the change for ruling 5 is on `main` and
merged here. Its tests must then be stable base against base without it.

**Planted changes.** Each is a one-line change to base's behaviour, built and run through the
full harness and compared with base. A change is killed when the comparison or a harness test
fails on it. All 16 are killed.

| Change | Killed by |
|---|---|
| A route refused for its params before dispatch is offered again | request sampling: `eth_getLogs` goes to the first span route |
| Request openness is read before the writes after a claim peer's answer | the claim-peer withheld pin: `0x42` answers instead of the deadline error |
| The claim mode is read before the census | the census-mode pin: `0x42` answers instead of `-32602` |
| A capacity local terminal keeps the peer's response attempt | the claim capacity scenario: `public_response_attempt` differs |
| Budget retry advice is one millisecond longer | the retry advice test |
| The replay-safe dispatch cap is 2, not 3 | 4 test failures, and `dispatch_limit` differs in every session |
| The first share of the budget is 59%, not 60% | the budget grid at 132 ms (26 against 25 ms) and the attempt cutoff pin |
| The attempt floor is 26 ms, not 25 | the budget grid at 75 ms |
| Invalid params answer `-32612` | three request sampling tests and seeds 16 and 39 |
| The final error ignores its precedence | the send-policy relay test: `-32000` instead of `-32005` |
| A breaker success effect becomes no effect | 122 tests |
| Learning skips capability errors | the learned-refusal tests |
| A claim success keeps the original lease | the missing `:claim_audit_succeeded` release, seed 8 and request sampling |
| Signed bytes have a dispatch limit of 0 | 12 test failures |
| Budget exhaustion reads differently | the request budget fractional-rate answer text |
| A deadline ending is neutral evidence, not censored | the hanging upstream test: `evidence_qualification` |
