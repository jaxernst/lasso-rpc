# Rests

A rest keeps normal reads away from a provider that refused for capacity. It belongs to one provider instance and one transport (HTTP or WebSocket) on one node, and every rule below is about that pair. One pure decision in `lib/lasso_core/` applies these rules. The shell measures send times, stores the result and reads it back.

## Words

- **Refusal**: a reply the classifier calls a capacity refusal (`rate_limit`), from any source: a client read, a head check or a chain identity probe, over HTTP or WebSocket.
- **Answer**: a success, meaning a reply with a `result` (including `null`), or a JSON-RPC error the classifier calls `execution_revert` (code 3, or revert wording or revert data). Nothing else is an answer: no HTTP 5xx, timeout, connection failure, reply that doesn't parse, or error in any other class, such as `server_error`, `internal_error`, `provider_error`, `network_error`, `auth_error`, `parse_error`, `invalid_request`, `invalid_params`, `method_not_found`, `method_error`, `chain_error`, `capability_violation`, `block_not_available`, `requires_archival`, `client_error`, `user_error`, `unclassified_server_error` or `unknown_error`. A reply that is neither a refusal nor an answer leaves the rest as it is.
- **Asked wait**: the wait a refusal states, from a `Retry-After` header or `retry_after` / `retry_after_ms` in the body. It is capped at 10 minutes, and zero means none. When none is stated and the wording says the plan is used up, the asked wait is an hour. A stated wait is never raised to an hour.
- **Send time**: the time, in whole milliseconds, at which the attempt starts, before the connection is taken from the pool or opened.

## State

A rest is three values: `from`, when the newest refusal arrived, in whole milliseconds; `until`, when the rest runs out; and `k`, how many rests have started since the provider last answered. The provider rests while `now < until`. `k` outlives the rest, and only an answer resets it.

A refusal is **stale** when its request's send time is at or before `from`. The request was already out before the provider's newest refusal arrived, so a stale refusal says nothing new about the provider.

## How long a rest lasts

`d(j) = min(250 ms × 2^j, 10 min)` is the rest at step `j`. At step 0 a rest lasts the asked wait if there is one, else 250 ms. At any later step it lasts the longer of the asked wait and `d(j)`.

## The rules

1. **Start.** A refusal that arrives while no rest is running starts one, and `from = now`. A fresh refusal rests at step `k`, then `k` goes up by one. A stale refusal rests at step `max(k - 1, 0)` and leaves `k` alone. This is what keeps one burst of refusals from counting as several: when 20 reads are in flight and the first refusal's 250 ms rest runs out before the others arrive, the late refusals rest 250 ms again and do not double. Doubling means Lasso tried again after a rest and was refused again.
2. **A refusal during a rest.** It sets `from = now`, and `until` becomes the later of `until` and `now` plus its asked wait. It never shortens the rest and never raises `k`.
3. **End.** A rest ends when it runs out, and `k` stays, so the next fresh refusal doubles. It also ends when the same instance and transport answers a client read or head check whose send time is strictly later than `from`. That sets `k = 0`. A probe's answer ends nothing. Taking the send time before the connection can only keep a rest that might have ended; it can never end one too soon.
4. **Older replies.** A reply to a request sent at or before `from` never ends a rest, shortens it or resets `k`. A stale refusal still rests the provider by rules 1 and 2, however late it arrives. No write of any kind shortens a running rest.
5. **Restarts.** A rest describes the provider's capacity, not a circuit breaker's lifetime, so it carries no breaker epoch. A breaker that restarts, a breaker not yet started and a socket that reconnects all leave the rest exactly as it was. Removing the instance from the configuration deletes it.
6. **Transports and probes.** WebSocket, HTTP, head checks and probes share the same classifier, the same decision and the same kind of stored rest. HTTP and WebSocket rest separately, so a provider's other transport keeps serving. Probes and head checks are HTTP and use the HTTP rest.
7. **One store.** The rest for an instance and transport is kept in one place. Every profile, route, strategy, head check, probe schedule and dashboard reads that one store, so every profile sees a recovery at once.

## While a rest runs

The resting provider ranks after every provider that isn't resting, and it still serves when nothing else can. That is how a topped-up plan is found before its hour ends. Scheduled HTTP head checks skip a resting HTTP route. Identity probes keep their own schedule and back off for 30 s after a capacity refusal.

Even spreading is a separate rule. For 10 s after any capacity refusal on a profile's chain, `balanced_fast` spreads reads evenly over the quick providers that aren't resting.

## Faults these rules rule out

The rest simulation plants each of these and must catch it:

1. A rest that never ends.
2. An answer already in flight ends a rest, because its send time is reckoned from when the reply arrived or compared in a different unit from `from`.
3. A refusal is dropped because no breaker is running.
4. A rest from an earlier breaker lifetime blocks the new breaker's rest.
5. WebSocket refusals follow a different rule from HTTP ones.
6. An hour's used-up rest is gone within a second. In the case seen, a head check sent before a probe's refusal was answered just after it, and its reckoned send time fell after the rest began.
7. One burst of refusals doubles the rest more than once.

The simulation sends random sequences through HTTP and WebSocket against fake upstreams. They mix refusals with and without asked waits, used-up wording, answers sent before and after a refusal, slow answers, bursts, breaker restarts, probes and two profiles sharing a provider. An oracle built from the rules above says, after every read, whether the provider should be resting. A failure prints the shortest sequence that breaks a rule.
