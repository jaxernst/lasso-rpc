# Intentional rulings

The pure request core behaves exactly as the merge base with `main`, except where an entry
below has been approved. Each entry says what the base does, what the branch does, who can
see the difference, why, and the test that pins it. Until an entry is approved, the branch
keeps the base behaviour at that place and the pin asserts the base behaviour. An approved
entry that changes what a client or an upstream sees becomes one named exception in the trace
differential's comparator (`@rulings` in `test/support/differential/compare.ex`), no wider
than the entry; an entry that no harness path can reach needs none.

Line numbers refer to the merge base. Paths without a directory are under
`lib/lasso/core/request/`.

## 1. A served answer is not withdrawn because the writes after it crossed the deadline

Status: proposed.

**Base.** `do_handle_owner_outcome` (`request_pipeline.ex:1518-1553`) handles an upstream
success after the breaker report, the probe request, the attempt projection, the knowledge,
shadow and learning observations, the census and the missing-block capture. In the
`{:ok, result}` arm of the head-policy decision, at `request_pipeline.ex:1538`, it checks the
request again when the request has a head policy, a missing-answer recovery in progress, or
a claim peer running (`require_open?`). That check reads the caller's liveness, then the
owner's shutdown flag, then the clock. Caller death wins: the answer is released and the
request ends abandoned. A clock at or past the deadline releases the answer and calls
`finalize_bounded_error(ctx, :deadline_exhausted)` (`request_pipeline.ex:1546-1552`), which
ends in one of two ways:

- with a missing-answer recovery in progress, `request_pipeline.ex:2407-2408` returns the
  held original through `return_original_null(ctx, :alternate_failed, ...)`
  (`request_pipeline.ex:2078-2097`): the client gets the original null or missing-block
  error, not a deadline error;
- otherwise the request answers `-32000` with reason `deadline_exhausted`; for a claim peer,
  `ClaimAudit.finish_failure` (`lib/lasso/core/support/claim_audit.ex:241-288`) sees the
  deadline, settles the audit as a local terminal and releases the held original.

An ordinary success, with no head policy, recovery or peer, is served without the check.

**Branch.** The arm at 1538 reads only the caller's liveness and the shutdown flag. An
answer the attempt completed before its cutoff is served whatever the clock reads after the
writes. Everything after the arm is unchanged: response qualification, the null and empty
checks, a later recovery decline and the claim settlement keep their own rules, and a
protected local publication grant (`request_pipeline.ex:215`) is a separate check this entry
does not touch.

**Who can see it.** A client whose request has a head policy (local or global), a recovery
alternate or a claim peer, when the writes after the answer cross the deadline: a stalled
scheduler, a slow telemetry handler or a slow store.

| Path | Base | Branch |
|---|---|---|
| Head policy, local or global acceptance | release, `-32000 deadline_exhausted` | the accepted answer |
| Claim peer success | release peer answer and held original, `-32000 deadline_exhausted`, audit `:local_terminal` | peer answer served, held original released as `claim_audit_succeeded`, audit `:served` |
| Recovery alternate, non-null | release alternate, return held original, decision `:alternate_failed` | alternate served, held original released as `:null_recovery_replaced`, decision `:replaced` |
| Recovery alternate, null | release alternate, return held original, decision `:alternate_failed` | alternate released as `:null_recovery_alternate_null`, held original returned, decision `:alternate_null` |
| Caller dead or owner shutting down | abandoned | abandoned |

The send ledger is the same on every path: the answer already arrived. The census,
provenance and the final request terminal follow the answer actually served.

**Why.** The deadline bounds the caller's wait for an upstream. Time Lasso spends on its own
bookkeeping after the answer arrived is not the upstream's, and ordinary successes are
already served this way.

**Pin.** `harness/test/request_sampling_test.exs`, "a claim peer's answer is withheld when the
writes after it cross the deadline", asserts the base answer today. Before approval it gains
one paired scenario for each row above, each slowing one observation writer past the
deadline, and asserts the base column; on approval the assertions flip to the branch column.

## 2. Whether a raw transaction may have been broadcast follows the typed ending

Status: proposed.

**Base.** `possible_broadcast?` (`request_pipeline.ex:1390-1404`) decides whether an
`eth_sendRawTransaction` attempt keeps its route for the confirmation lookup. It rules out a
proven unsent attempt, a success and a `-32601` response, then runs the attempt's error
through the rejection rules (`TransactionOutcome.reason/1`,
`lib/lasso/core/support/transaction_outcome.ex:289-297`): only an error that matches no rule
(`:other`) keeps the route. Errors that never came from the upstream go through the same
rules:

- a transport failure reported as sent by a configured adapter whose normalized message reads
  like a listed rejection;
- a response the upstream did send that Lasso refused to retain because it exceeded the local
  safety envelope (`lib/lasso/core/transport/http/http.ex:337-353`): its `-32005` code maps to
  the `:capacity` rule, so the route is dropped although the upstream received the bytes and
  answered.

Stock transports do not produce the first case: the stock HTTP adapter commits status
rejections for signed sends as upstream responses, its timeout and network messages are
fixed, and an owner deadline carries an atom, not a message.

**Branch.** The rejection rules read only an upstream response's own error. An ending that is
not an upstream response keeps its route unless it proves the bytes were not sent. A
response ending whose error Lasso produced locally is in scope: the upstream answered, so the
bytes arrived, and Lasso's own message cannot prove the transaction was refused. An upstream
response that matches a stop rule keeps today's result.

**Who can see it.** A raw-transaction client whose attempt ended with one of the two errors
above, when a later send is rejected. Base leaves that route out of the lookup and can answer
with the later rejection; the branch also looks the transaction up there, which is one more
read to that upstream with its own health evidence, and can answer with its confirmation or
an indeterminate result. The original send's health writes run before this decision and do
not change.

**Why.** A local message cannot prove the upstream did not broadcast. Typed endings say what
was sent; wording does not.

**Pin.** A table over `LassoCore.Ending.possible_broadcast?/2`, and a routed scenario: an
oversized answer to the first send, a stop-list rejection from the second, and a lookup that
finds the transaction on the first route. A paired negative keeps an authentic stop-list
refusal from the upstream dropping its route.

## 3. Responses that will never be handed off are released exactly once

Status: proposed.

**Base.** When head policy rejects a success (`request_pipeline.ex:1529-1531`), the pipeline
releases that success and finishes with the policy's error. A held missing-answer original
(`ctx.null_recovery.original`) would not be released on that path. The state cannot occur on
the unary path:

- recovery starts only when the request has no head policy (`null_recovery.ex:34-39`);
- `HeadPolicy.initialize` runs once, before the loop, and the unmanaged branch installs no
  policy (`lib/lasso/core/request/head_policy.ex:114`);
- the publication guard error in `HeadPolicy.accept` applies only to protected acquisitions,
  whose methods and selectors cannot satisfy missing-block recovery
  (`lib/lasso/core/block_publication/admission.ex:135-140`, `missing_block.ex:59-67`).

**Branch.** At the finish, the step function releases every response the request holds that
will never be handed off, exactly once, with the reason of the path that discarded it. A
response that is returned, held as the original answer or handed to the ingress keeps its
lease and its owner. Lease cleanup for a direct caller that outlives the request still
follows its monitored owner, as today.

**Who can see it.** No one today. The rule keeps the release correct if the gate above ever
changes.

**Why.** One release rule at the finish replaces a gate elsewhere that keeps two states
apart.

**Pin.** A step-function test that holds an original and then halts on head policy, and
expects one release for it; a property that every finish releases each response it discards
once and never one it hands off; and a harness test that pins the invariant above, that no
unary request reaches recovery with a head policy (extraction move 9).

## 4. A finished request ignores every later event

Status: proposed.

**Base.** No caller feeds a finished request. The attempt owner closes its authorization,
stops its task, drains matched retired results and releases or monitors their capacity before
it returns (`request_owner.ex:367-379, 488-500, 577-617, 644-661`), and an unrelated or
already retired message is never taken as the completion of a new attempt.

**Branch.** A law over the step function: for every finished state and every event,
`step` returns the same state and emits no send, no write and no finish. When the event
carries response capacity, it emits exactly one release for it, and nothing else.

**Who can see it.** No one through the RPC endpoint. A caller of the core that delivers queued
events after the finish.

**Why.** A finished machine must be safe to feed. A consumer that drains a queue should not
have to know which events can still arrive.

**Pin.** The law, as a property over generated finished states and events (extraction move
9). It holds of the base by construction, so it needs no comparator exception.

## 5. Silence through an attempt's allotted window is one ending

Status: proposed. The fix is a shell change made against `main`, so the base itself loses the
race and the differential needs no projection or exception for it.

**Base.** An upstream that stays silent until the attempt's cutoff ends the attempt one of two
ways, depending on which timer is handled first.

- The stock HTTP adapter's outer wait (`Task.yield` at
  `lib/lasso/core/transport/http/adapters/finch.ex:402`) uses the time left floored to whole
  milliseconds, measured before admission, the final gate, the provider budget and task
  creation (`finch.ex:145-162, 198-223, 376-418`). When it expires it kills the request task,
  so the connection is never reused with an unfinished reply, and reports a transport timeout
  stamped up to about a millisecond before the cutoff.
- The attempt owner's cutoff timer is rounded up (`request_owner.ex:563-570`). When it is
  handled first, the owner stops the transport and the attempt ends as a deadline; a
  transport completion stamped at or after the cutoff is also a deadline
  (`request_owner.ex:178-182`).

The two endings agree on the public answer (`-32007` on a lone route, the spare's answer
otherwise), on fallback and on the probe request (`request_pipeline.ex:1183-1188` asks for one
after either). They differ in evidence: a transport timeout is a reliability failure
(`:transport_failure`, attempt outcome `:service_failure`), a deadline is censored
(`:deadline`, outcome `:timeout`). The WebSocket transport takes the owner's cutoff as its own
deadline (`lib/lasso/core/transport/websocket/websocket.ex:233-239`) and has no early timer,
so the race is HTTP only.

**Fix.** The stock HTTP adapter waits for its request task until the absolute attempt
deadline, rounded up to the next millisecond, so its own expiry is never stamped before the
cutoff and the owner judges it the deadline whichever timer it handles first. Killing the task
before the connection can be reused is unchanged.

An independent shorter timeout, a refused connection, an authorization timeout, a closed
socket, an explicit refusal before the write and a timely response rejected by retention keep
their own endings and proof.

**Who can see it.** Provider health and routing evidence, which stop recording a reliability
failure for these silences. Clients see no change.

**Why.** One silence should have one meaning, and an upstream should not be judged to have
failed before its allotted window ended.

**Pin.** `harness/test/silent_upstream_test.exs`: the stock adapter called directly against a
silent upstream never returns before its deadline (the adapter-first order); and for HTTP with
and without write acknowledgement and for WebSocket with and without it, on a spare and a lone
route, the silent attempt's terminal event is the deadline, with the public answer, the send
count, the failovers and the dispatch count asserted. The base-against-base run then shows no
race, and `test/support/differential/trace.ex` drops its projection of it.

## Kept with a fresh sample

These places read the clock, the caller's liveness or live configuration after effects. The
branch keeps the base behaviour by giving the core an event after those effects. The
[sampling table](../pure-request/README.md#sampling-table) lists every place.
