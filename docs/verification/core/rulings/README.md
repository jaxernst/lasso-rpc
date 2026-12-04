# Intentional rulings

The pure request core behaves exactly as the merge base with `main`, except where an entry
below has been approved. Each entry says what the base does, what the branch does, who can
see the difference, why, and the test that pins it. Until an entry is approved, the branch
keeps the base behaviour at that place and the pin asserts the base behaviour. An approved
entry that harness traffic reaches becomes one named expectation in the trace differential's
comparator (`@ruled` and `@repeated_release` in `test/support/differential/compare.ex`), no
wider than the entry: the difference it names must appear, and no other may; an entry that no
harness path can reach needs none.

Line numbers refer to the merge base. Paths without a directory are under
`lib/lasso/core/request/`.

## 1. A served answer is not withdrawn because the writes after it crossed the deadline

Status: approved.

**Scope.** One read in one place. `do_handle_owner_outcome` (`request_pipeline.ex:1518-1553`)
reaches the `{:ok, result}` arm of the head-policy decision after head qualification
(`HeadPolicy.accept`, writer 4 in the [outcome writer order](../pure-request/README.md#outcome-writer-order))
and after every writer through the census at 1175 and the missing-block capture. When the
request has a head policy (local or global), a missing-answer recovery in progress or a claim
peer running (`require_open?`, 1534-1536), the arm calls `request_open`: the caller's liveness,
then the owner's shutdown flag, then the clock. The branch drops the clock from this call and
keeps the other two reads in the same order: the core asks `:caller_open?` there instead of
`:request_open`. Every other check keeps its rule: an ordinary success still has no check, the
local publication grant at 215, the null, empty and decline checks in `serve_success`, the
claim settlement's own clock read in `ClaimAudit.finish_failure` and every other
`request_open` site.

**Base.** A clock at or past the deadline releases the answer as `:deadline_exhausted`, credits
the route with a success in the attempt history without its latency, and calls
`finalize_bounded_error(ctx, :deadline_exhausted)` (`request_pipeline.ex:1546-1552`): with a
recovery in progress, `request_pipeline.ex:2407-2408` returns the held original through
`return_original_null(ctx, :alternate_failed, ...)` (2078-2097); otherwise the request answers
`-32000` with reason `deadline_exhausted`, and for a claim peer `ClaimAudit.finish_failure`
(`lib/lasso/core/support/claim_audit.ex:241-288`) releases the held original and settles the
audit as `:local_terminal`.

**Branch.** The accepted answer goes to `serve_success` exactly as an answer that arrived with
time left: the recovery clauses at 1937-1958, then `handle_success`.

Each row as the trace differential recorded it on its pin, base then branch. A served answer's
lease is handed to the caller and released as `:sent` after the write.

| Path | Answer | Terminal and credited route | Releases | Recorded decision |
|---|---|---|---|---|
| Head policy, local or global, accepted | `-32000 Request deadline exhausted`, reason `deadline_exhausted` → the header | a dispatched deadline, no route → the upstream's response, crediting it | answer `:deadline_exhausted` → answer `:sent` | none |
| Claim peer success | `-32000 Request deadline exhausted` → the peer's answer | a dispatched deadline, no route → the peer's response, crediting the peer | peer answer `:deadline_exhausted`, held original `:claim_audit_local_terminal` → held original `:claim_audit_succeeded`, peer answer `:sent` | audit `:local_terminal` → `:served` |
| Recovery alternate, not null | the held null → the alternate's block | the original's response, crediting the lagging route → the alternate's response, crediting the alternate; missing-block result `:missing` → `:present` | alternate `:deadline_exhausted`, held null `:sent` → held null `:null_recovery_replaced`, alternate `:sent` | `:alternate_failed` → `:replaced` |
| Recovery alternate, null | the held null, unchanged | the original's response, unchanged | alternate `:deadline_exhausted` → `:null_recovery_alternate_null`; held null `:sent` in both | `:alternate_failed` → `:alternate_null` |
| Caller gone or owner shutting down | abandoned, answer released `:caller_abandoned` | unchanged | unchanged | unchanged |

Two rows change an error into an answer, one changes which answer is served, and the null
alternate changes only how its answer is released and the decision it records.

**What does not change.** Physical sends: the answer has arrived and no path above sends
again. Every write before the arm, which has already run when the check is made: the breaker
report, the probe request, the attempt projection, the knowledge, shadow and learning
observations, the census at 1175 and the missing-block capture. Circuit and health state follow
those writes, so they do not change either. The trace differential found no difference outside
each pin's own request.

**Why.** The deadline bounds the caller's wait for an upstream. Time Lasso spends on its own
writes after the answer arrived is not the upstream's, and ordinary successes are already
served this way.

**Pins.** Each slows the census writer for the accepted answer past a 600 ms deadline and
asserts the branch column. They fail on base, and the trace differential expects exactly that:
`@ruled` in `test/support/differential/compare.ex` names each pin's request and the fields and
ledger streams in which it differs from base, and every one of them must differ.

| Path | Test |
|---|---|
| Head policy | `harness/test/request_sampling_test.exs`, "a head-policy answer is served though the writes after it cross the deadline" |
| Claim peer | `harness/test/request_sampling_test.exs`, "a claim peer's answer is served though the writes after it cross the deadline" |
| Recovery alternate, not null | `harness/test/missing_block_recovery_test.exs`, "an alternate's block is judged though the writes after it cross the deadline" |
| Recovery alternate, null | `harness/test/missing_block_recovery_test.exs`, "an alternate's null is judged though the writes after it cross the deadline" |
| Caller gone | `harness/test/request_sampling_test.exs`, "a caller gone while the writes after a head-policy answer run abandons the request" |

## 2. Whether a raw transaction may have been broadcast follows the typed ending

Status: proposed.

**Base.** `possible_broadcast?` (`request_pipeline.ex:1394-1404`) decides whether an
`eth_sendRawTransaction` attempt is added to `possible_broadcasts`. It returns false for an
attempt proven not sent, a success and a `-32601` response; otherwise, when the owner outcome
carries a `JError`, it returns true only when the rejection rules
(`TransactionOutcome.reason/1`, `lib/lasso/core/support/transaction_outcome.ex:130-138`) match
no rule (`:other`), and an outcome with no `JError` returns true.

The rules read the error the pipeline holds, which is not always the upstream's own. The stock
HTTP adapter has two response limits, and both commit the same attempt fact, a response with
code `-32005` and category `:local_capacity_rejection`:

| Limit | Where | Error the pipeline holds | `reason/1` | Keeps the route | `retriable?` |
|---|---|---|---|---|---|
| Stream limit: a body or declared length over the per-response limit | `finch.ex:543-557`, then `normalize_transport` (`http.ex:244-245`) | `-32004 Upstream transport failed` (`transaction_outcome.ex:73-117`), category `:ambiguous` | `:other` | true | true |
| Handoff limit: a validated answer refused retention | `http.ex:334-356`, `400-422` | `-32005 Upstream response exceeded the local safety envelope`, category `:local_capacity_rejection` (`error_normalizer.ex:168-182`) | `:capacity` | false | false |

**Branch.** The rejection rules read only an upstream response's own error. An attempt fact
says where an error came from: a response fact with category `:local_capacity_rejection` is
Lasso's refusal of an answer the upstream sent, and any other response fact carries the
upstream's error. A response ending whose error Lasso produced keeps its route, because the
upstream answered and the bytes arrived. A success and a real `-32601` from the upstream keep
returning false, and an authentic upstream error keeps every rejection rule, including
`:capacity`.

**Who can see it.** No client or upstream, through the stock transports. The two disagree only
on the handoff limit, and that error is not retriable, so the attempt is always the request's
last. `transaction_confirmation.ex:88-91` uses `possible_broadcasts` only when it holds a route
other than the terminal attempt's, so the list is empty in both, and the lookup set
(`transaction_confirmation.ex:162-189`) is the answered route in both, because the terminal
fact is a response. The lookups, their order and count, the released error and the answer are
the same.

A configured adapter can see it: one that reports a dispatched transport failure whose message
matches a stop rule, followed by another attempt that is rejected. Base leaves the first route
out of the lookup; the branch looks there too, which can turn the later rejection into the
confirmed hash or an indeterminate answer, and adds that route's lookup read.

**Why.** A message Lasso wrote cannot prove the upstream refused the transaction. Typed endings
say what was sent; wording does not.

**Pins.** `test/lasso_core/possible_broadcast_test.exs` builds both limits' real errors and
their shared fact and asserts code, `reason/1`, kept route and `retriable?`:
`{-32004, :other, true, true}` and `{-32005, :capacity, false, false}`.

Numbers 3 and 4 are [laws of the core](../pure-request/README.md#laws-of-the-core): properties no
client or upstream can see differ from base.

## 5. Silence through an attempt's allotted window is one ending

Status: approved, on `main` as 549f3e034 and merged here, so the base itself answers the
deadline whichever timer is handled first. Which of them stops the request task still decides
whether that task releases its lease, so the differential keeps its silent-upstream order: a
transport inside an attempt owner's worker waits for the owner's cutoff.

**Scope.** The stock HTTP adapter's own timer for an attempt, and the answer a replay-safe
request gives when its last allowed send ends that way. Probes, config validation and
discovery (`lib/lasso/providers/probe_coordinator.ex`, `lib/lasso/config/config_validator.ex`,
`lib/lasso/discovery/`) call the adapter with no attempt owner; for them the same wait ends up
to about a millisecond later and still returns `{:error, :timeout}`.

**Base.** An upstream that stays silent until the attempt's cutoff ends the attempt one of two
ways, depending on which timer is handled first.

- The adapter's outer wait (`Task.yield` at `lib/lasso/core/transport/http/adapters/finch.ex:402`)
  uses the time left floored to whole milliseconds, measured before admission, the final gate,
  the provider budget and task creation (`finch.ex:145-162, 198-223, 376-418`). When it
  expires it kills the request task, so the connection is never reused with an unfinished
  reply, and reports a transport timeout stamped up to about a millisecond before the cutoff.
- The attempt owner's cutoff timer is rounded up (`request_owner.ex:563-570`). When it is
  handled first, the owner stops the transport and the attempt ends as a deadline; a
  transport completion stamped at or after the cutoff is also a deadline
  (`request_owner.ex:178-182`).

Both endings are timeout failures for live health and the breaker
(`lib/lasso/core/support/circuit_breaker.ex:1312-1315` maps each to `:timeout`), and both ask
for a probe (`request_pipeline.ex:1183-1188`). They differ in the learned label (a transport
failure against a censored deadline), in the latency input (a measured failure against a
censored one) and in diagnostics, and a client can see them differ:

| Request | Transport timeout first | Deadline first |
|---|---|---|
| `eth_sendRawTransaction` on a lone route | `-32004 Upstream timeout` | `-32007 Request timeout` |
| `eth_sendRawTransactionSync` on a lone route | `-32000` indeterminate, with `upstream_message` | `-32000` indeterminate, no `data` |

On `main` at 39f09538a, six samples of each raw send split three and three between `-32004`
and `-32007`. A replay-safe read whose third and last allowed send is the silent one answers
with that attempt's error. At the pinned base it answered `-32007 Request timeout` in 3 of 16
runs and `-32000 Unknown error: :deadline_expired`, category `:unknown_error`, in 13 of 16.

The WebSocket transport takes the owner's cutoff as its own deadline
(`lib/lasso/core/transport/websocket/websocket.ex:233-239`) and has no early timer, so the race
is HTTP only.

**Fix.**

1. The adapter waits for its request task until the absolute attempt deadline, rounded up to
   the next millisecond, so its own expiry is never stamped before the cutoff and the owner
   judges it the deadline whichever timer it handles first. Killing the task before the
   connection can be reused is unchanged. An independent shorter timeout, a refused
   connection, an authorization timeout, a closed socket, an explicit refusal before the
   write and a timely response rejected by retention keep their own endings.
2. At the dispatch limit the last attempt's error is the answer. The owner reports a
   dispatched attempt's cutoff as the atom `:deadline_expired`, which rendered as
   `-32000 Unknown error`. That answer becomes the one a lone route's cutoff gives
   (`owner_terminal_error`): `-32007 Request timeout`, category `:timeout`, not retriable,
   with the breaker penalty kept. An attempt proven never dispatched returns its send to the
   budget first, so it never ends at the limit and keeps its own retriable timeout.

**Who can see it.** Clients of the raw sends in the table, which get the deadline column in
every sample, and of the read at the dispatch limit, which gets `-32007 Request timeout`.
Provider evidence for these silences is always the censored deadline.

**Why.** One silence should have one meaning, and an upstream should not be judged to have
failed before its allotted window ended. An answer should name the timeout it is.

**Pins.** `harness/test/silent_upstream_test.exs`:

- the default HTTP adapter called directly against a silent upstream never expires before its
  deadline;
- an HTTP and a WebSocket upstream silent through the attempt's window end at the cutoff on a
  spare route and on a lone one;
- an exact raw send answers `-32007 Request timeout` and a sync raw send answers
  indeterminate without the upstream's message, in every sample, each with one send;
- two refusing routes and a silent third answer `-32007 Request timeout`, category
  `:timeout`, not retriable, with a breaker penalty, three dispatches and a censored ending,
  in every sample, through the client and through the pipeline;
- a third send held past its cutoff before it leaves is proven never dispatched, so the
  request ends with every route tried after two dispatches and answers with its retriable
  timeout.

## 6. A contraction with either apostrophe negates a quota phrase

Status: approved.

**Base.** `quota_exhausted?/1` reads a clause as negated when it matches
`\b\w+n['’]t\b` (`lib/lasso/core/support/error_classification.ex:515`). The pattern has no
Unicode flag, so `’` is three separate bytes in the character class, and a contraction
written with it never matches. "limit isn't exceeded" is not quota exhaustion; "limit isn’t
exceeded" is.

**Branch.** Both apostrophes negate: the pattern is `\b\w+n(?:'|’)t\b`, the curly
apostrophe's three bytes matched as one sequence. Only the apostrophe changes; the pattern
still has no Unicode flag, so `\b` and `\w` keep their byte meaning.

**Who can see it.** An upstream whose error message uses a curly contraction near quota
wording: base treats its upstream as out of quota, with the cooldown and routing that follow;
the branch does not.

**Why.** The pattern was written to accept both apostrophes.

**Pin.** `test/lasso_core/classify_rulings_test.exs` asserts that both spellings negate and
that the same clause without the contraction is still quota exhaustion. No harness test sends
such a message, so the trace differential needs no exception.

## 7. The classified part of a message is its first 4,096 bytes

Status: approved.

**Base.** The classifier reads the first 4,096 graphemes of an upstream message
(`error_classification.ex:57, 793`). Where grapheme boundaries fall depends on the Unicode
tables of the runtime, so a phrase near the cut of a long non-ASCII message can be read on one
runtime and not another.

**Branch.** The classifier reads the first 4,096 bytes and trims what its bit patterns mark as
an unfinished sequence at the end (`LassoCore.Classify.bounded_message/1`): a byte of the form
`110xxxxx`, `1110xxxx` or `11110xxx` among the last four, followed only by continuation bytes
(`10xxxxxx`), fewer than its pattern declares. The rule reads the bit patterns alone. It trims a
byte that cannot begin valid UTF-8, such as `0xC0`, and it does not look past the cut, so a lead
byte is trimmed even when the byte after the cut is ASCII and no sequence straddled the cut. Any other byte at the cut, valid
UTF-8 or not, is kept as it is, so invalid bytes are read as base reads them, as bytes. A message of 4,096 bytes or fewer is read whole, as before. The log range
detector's own 4,096-grapheme cut (`lib/lasso/core/support/log_range_limit.ex:164`) is shell
code and is unchanged.

**Who can see it.** It differs from main only for an upstream error over 4,096 bytes with
multi-byte text where the deciding phrase sits past byte 4,096. The `message_fingerprint` the
classification telemetry reports is taken over the bounded message, so it changes wherever the
byte cut and base's grapheme cut keep different text: a message longer than 4,096 bytes whose
first 4,096 graphemes run past its first 4,096 bytes, less any trimmed tail. A message whose
first 4,096 bytes are ASCII keeps the same text under both cuts. On one runtime, the same message changes
classification: a quota phrase after 1,400 copies of `é` written as `e` and a combining mark
(4,200 bytes, 1,400 graphemes) is quota exhaustion on base and is not read on the branch.

**Why.** A constant-time size check replaces walking graphemes on every error, and the core's
answer no longer depends on the runtime's Unicode version.

**Pin.** `test/lasso_core/classify_rulings_test.exs` asserts that the quota phrase after 1,400
combining sequences is not read and one after 1,300 is, that the cut falls back to a whole code
point, and that stray continuation bytes at the cut are kept while an unfinished sequence is
dropped. In the trace differential, the second ambiguous failure of "signed envelope methods
stay in the transaction set and ambiguous responses end indeterminate"
(`harness/test/send_policy_test.exs`, 10,000 copies of `ambiguous λ `) differs from base in
that fingerprint alone, in the stream of the process that classified it (`@ruled` in
`test/support/differential/compare.ex`).

## 8. A locally settled claim's original is released once

Status: approved.

**Base.** When a claim audit settles as a local terminal, `ClaimAudit.finish_failure` releases
the held original as `:claim_audit_local_terminal`
(`lib/lasso/core/support/claim_audit.ex:242-262`). The terminal error that answers instead
carries no lease, so `finalize_selected_error` (`request_pipeline.ex:2343-2354`) then releases
the last error as `:translated_or_replaced`, and when the last error is that same original the
lease is released twice.

**Branch.** In that case only, the last error's replacement emits no release for a lease the
claim audit first released as `:claim_audit_local_terminal` (`LassoCore.Leases.replace_settled/4`,
called from `finalize_selected_error` when the claim audit settled as `:local_terminal`). A
lease the request released for any other reason is released again, as base does. Every other
discard keeps base's commands, a repeated release included: a release, a replacement on any
other path, and a lease reaching a finished request.

**Who can see it.** No client or upstream. The lease table ignores a token it no longer holds
(`lib/lasso/core/transport/upstream_admission.ex:756-758, 796-799`), so the repeat costs one
call to an admission worker.

**Why.** One release per lease is the ledger's law, and the repeat is a round trip on the
request path that changes nothing.

**Pins.** The scenario "a claim audit whose decision writer is slowed past the deadline"
(`harness/test/support/differential_scenarios_test.exs`) holds the audit's first decision past
the deadline, so the audit settles as a local terminal before any peer is tried and the last
error is still the original. In that scenario only, the trace differential drops one
replacement release of each lease base released as a local terminal (`@repeated_release` in
`test/support/differential/compare.ex`) and requires base to have shown it there, so the branch
must release the original exactly once and keep every other release; every other session is
compared with base's releases as they are. `test/lasso_core/laws_test.exs` asserts that every
discard yields its release, a repeated one included, except a replacement through
`replace_settled/4` of a lease first released as a local terminal.

## Kept with a fresh sample

These places read the clock, the caller's liveness or live configuration after effects. The
branch keeps the base behaviour by giving the core an event after those effects. The
[sampling table](../pure-request/README.md#sampling-table) lists every place.
