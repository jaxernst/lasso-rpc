# Intentional rulings

The pure request core behaves exactly as the merge base with `main`, except where an entry
below has been approved. Each entry says what the base does, what the branch does, who can
see the difference, why, and the test that pins it. Until an entry is approved, the branch
keeps the base behaviour at that place and the pin asserts the base behaviour. Each
approved entry becomes one named exception in the trace differential's comparator
(`@rulings` in `test/support/differential/compare.ex`), no wider than the entry.

Line numbers refer to the merge base. Paths without a directory are under
`lib/lasso/core/request/`.

## 1. An answer already received is served when bookkeeping then crosses the deadline

Status: proposed.

**Base.** After a successful attempt, `run_owned_attempt` (`request_pipeline.ex:1121-1176`)
reports to the breaker, requests a probe, records the attempt projection, the knowledge and
shadow observations, the learning observation and the claim census, and then
`do_handle_owner_outcome` decides. For a head-policy request, a missing-answer recovery
alternate or a claim audit peer, it checks the caller and the deadline again
(`request_pipeline.ex:1534-1550`). If those writes ran past the deadline, it releases the
answer and returns `-32000` with reason `deadline_exhausted`. An ordinary success is served
without that second check.

**Branch.** An answer whose attempt ended before its cutoff is served, however long the
writes after it take. The caller check stays: an abandoned caller still gets nothing.

**Who can see it.** A client of a head-policy request, a recovery alternate or a claim peer
whose observation writes are slow: a stalled scheduler, a slow telemetry handler or a slow
store. Base answers with a deadline error after spending the sends; the branch answers with
the result.

**Why.** The deadline bounds the caller's wait for an upstream. Time spent on Lasso's own
bookkeeping after the answer arrived is not the upstream's, and ordinary successes are
already served this way.

**Pin.** `harness/test/request_sampling_test.exs`, "a claim peer's answer is withheld when the
writes after it cross the deadline". It asserts the base answer today and asserts the
result once this ruling is approved.

## 2. Whether a raw transaction may have been broadcast follows the typed ending

Status: proposed.

**Base.** `possible_broadcast?` (`request_pipeline.ex:1394-1404`) decides whether an
`eth_sendRawTransaction` attempt keeps its route for the confirmation lookup. After a
dispatched transport failure, an invalid response, a deadline or a local safety error, it
still runs the normalized error through the rejection wording matcher
(`TransactionOutcome.reason/1`). If a locally produced message happens to read like a
recognized rejection, the route is dropped even though the bytes may have reached the
upstream.

**Branch.** For an ending that is not an upstream response, the decision follows the
ending's type and dispatch certainty only. The wording matcher applies to upstream response
errors, which carry the upstream's own words.

**Who can see it.** A raw-transaction client whose attempt ended without an upstream response
but with an error whose text matches a known rejection. Base leaves that route out of the
lookup and can answer with a later rejection; the branch looks the transaction up there and
can answer with its confirmation or an indeterminate result. No stock transport is known to
produce such an error today.

**Why.** A local message cannot prove the upstream did not broadcast. Typed endings say what
was sent; wording does not.

**Pin.** A table test of the moved function, written with it (extraction move 4).

## 3. A head-policy halt during missing-answer recovery releases the held original

Status: proposed.

**Base.** When head policy rejects a success (`request_pipeline.ex:1529-1531`), the pipeline
releases that success and finishes with the policy's error. If a missing-answer recovery
were in progress, its held original (`ctx.null_recovery.original`) would not be released;
its response capacity would stay held until the request's process exits. The combination
cannot happen today: recovery starts only when the request has no head policy
(`null_recovery.ex:34-37`).

**Branch.** Every finish releases every response the request still holds, whichever path
reaches it.

**Who can see it.** No one today.

**Why.** One release rule at the finish replaces a gate elsewhere that keeps two states
apart, and stays correct if that gate ever changes.

**Pin.** A step-function test that holds an original, then halts on head policy, and expects
a release command for it (extraction move 9).

## 4. Any event after the finish is ignored

Status: proposed.

**Base.** The request process returns at the finish, so nothing is delivered to a finished
request. A transport completion that arrives late is dropped by the attempt owner and its
capacity released (`request_owner.ex:143-196`).

**Branch.** `step` on a finished request returns the same state and no commands, for every
event. Late capacity is released by the shell, as today.

**Who can see it.** No one through the RPC endpoint. A caller of the core that delivers
queued events after the finish.

**Why.** A finished machine must be safe to feed. A consumer that drains a queue should not
have to know which events can still arrive.

**Pin.** A law over the step function: for every finished state and every event, no commands
and no state change (extraction move 9).

## 5. An upstream silent until the attempt cutoff ends as a deadline

Status: proposed for C3, when the attempt judgement moves into the core.

**Base.** The HTTP adapter derives its receive timeout from the attempt deadline rounded down
to whole milliseconds (`lib/lasso/core/transport/http/adapters/finch.ex:146-158, 376-418`).
The attempt owner's cutoff timer is rounded up (`request_owner.ex:563-570`). An upstream that
stays silent ends the attempt either way, depending on which timer is handled first:

- as a transport timeout: a reliability failure for the breaker and knowledge, one more
  retry, an ambiguous census entry and, if it is the last attempt, a retriable `-32007`;
- as a deadline: a censored sample and `-32000` with reason `deadline_exhausted`.

A priority read whose primary stays silent, repeated 40 times on one build, ended its
shortened first attempt as a transport timeout 12 or 13 times and as a deadline the rest. A
request whose only attempt runs to the request's deadline ends as a transport timeout every
time, because the adapter's rounded-down timer always fires first there.

**Branch.** A transport timeout that the adapter raised because the attempt deadline
arrived is judged as the deadline it is.

**Who can see it.** Clients, who get one of two error codes for the same silence, and provider
health, which records a reliability failure or a censored sample at random. A client whose
only attempt runs out would get `deadline_exhausted` instead of today's `-32007`.

**Why.** One silence should have one meaning. The core can judge it once endings carry their
completion time.

**Pin.** A table test of the attempt judgement (extraction move 12), and the trace
differential's base-against-base run, which then needs no projection for this race.

## Kept with a fresh sample

These places read the clock, the caller's liveness or live configuration after effects. The
branch keeps the base behaviour by giving the core an event after those effects. The
[sampling table](../pure-request/README.md#sampling-table) lists every place.

- Openness checks after a checked method-not-found, an audit denial, a recovery decline and
  a held original's return (`request_pipeline.ex:2041, 2082, 2318-2320`).
- Claim audit mode and log span translation, read after the commit, census and missing-block
  writes (`request_pipeline.ex:1621-1634`).
- Retry advice after every route refused on budget: the refusal time and the exhaustion time
  are each read in whole milliseconds, as now (`request_pipeline.ex:823, 1418`).
- The first send's 60 percent share, decided with the clock and the fallback flag read at
  reservation (`request_pipeline.ex:972, 1016-1026`).
- The knowledge epoch and dispatch time, read before the previous error is retired
  (`request_pipeline.ex:1081-1093`).
