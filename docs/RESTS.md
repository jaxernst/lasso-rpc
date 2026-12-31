# Rests

A rest keeps normal reads away from a provider that refused for capacity. It belongs to one provider instance and one transport (HTTP or WebSocket) on one node, and every rule below is about that pair. One pure decision, `LassoCore.Rest.next/4`, applies these rules. The shell takes send times, stores the result with `InstanceState.rest/4` and reads it back.

## Words

- **Refusal**: a reply the classifier calls a capacity refusal (`rate_limit`), from any source: any request sent through the request pipeline, or a chain identity probe, over HTTP or WebSocket. A contract's revert is not one, whatever its message says: for a signed send, that is code 3, revert data or a node's revert wording, such as "execution reverted". The exception is HTTP 402 or 429, where every reply is a refusal.
- **Answer**: a success, meaning a reply with a `result` (including `null`). Nothing else is an answer: no JSON-RPC error of any class, an execution revert included, no HTTP 5xx, timeout, connection failure or reply that doesn't parse. A reply that is neither a refusal nor an answer leaves the rest as it is.
- **Asked wait**: the wait a refusal states, from a `Retry-After` header, else `retry_after_ms` or `retry_after` in the body, else the message. It is capped at 10 minutes. Zero means none, so a zero in one place gives way to a wait stated in the next. When none is stated and the status is HTTP 402 or the wording says the plan is used up, the asked wait is an hour. At any other status, a limit that refills every second or minute never asks for the hour, and neither does wording that may be about one request. A stated wait is never raised to an hour. Reads, signed sends, head checks and probes all take their asked wait from the same function. Two gaps remain when the body isn't a valid JSON-RPC reply. At HTTP 402 or 429, a read, signed send or head check takes a wait only from the header. At any other status, a signed send's refusal doesn't use the header, and may miss a wait in the body. For a read or head check, a plain-text 5xx is a server error, not a refusal, so its wait isn't read.
- **Send time**: the time, in whole milliseconds rounded down, at which the request started, before any check of whether its provider rests. For a client read it is when Lasso received the request; for a head check, just before its schedule checks for a rest; for another of Lasso's own reads, when that read starts; for a probe, just before the probe is sent. Every attempt of one request shares it.

## State

A rest is three values: `from`, when the newest refusal arrived, in whole milliseconds; `until`, when the rest runs out; and `k`, how many fresh refusals have started a rest since the provider last answered. The provider rests while `now < until`. `k` outlives the rest, and only an answer resets it.

A refusal is **stale** when its request's send time is at or before `from`. The request was already out before the provider's newest refusal arrived, so a stale refusal says nothing new about the provider.

## How long a rest lasts

`d(j) = min(250 ms × 2^j, 10 min)` is the rest at step `j`. At step 0 a rest lasts the asked wait if there is one, else 250 ms. At any later step it lasts the longer of the asked wait and `d(j)`.

## The rules

1. **Start.** A refusal that arrives while no rest is running starts one, and `from = now`. A fresh refusal rests at step `k`, then `k` goes up by one. A stale refusal rests at step `max(k - 1, 0)` and leaves `k` alone. This is what keeps one burst of refusals from counting as several: when 20 reads are in flight and the first refusal's 250 ms rest runs out before the others arrive, the late refusals rest 250 ms again and do not double. Doubling means Lasso tried again after a rest and was refused again.
2. **A refusal during a rest.** It sets `from = now`, and `until` becomes the later of `until` and `now` plus its asked wait. It never shortens the rest and never raises `k`.
3. **End.** A rest ends when it runs out, and `k` stays, so the next fresh refusal doubles. It also ends when the same instance and transport answers any request sent through the request pipeline (a client request, a head check, a backfill or another of Lasso's own reads) whose send time is strictly later than `from`. That sets `k = 0`. A probe's answer ends nothing. Taking the send time before the rest check can only keep a rest that might have ended; it can never end one too soon.
4. **Older replies.** A reply to a request sent at or before `from` never ends a rest, shortens it or resets `k`. A stale refusal still rests the provider by rules 1 and 2, however late it arrives. No refusal or older reply shortens a running rest.
5. **Restarts.** A rest describes the provider's capacity, not a circuit breaker's lifetime, so it carries no breaker epoch. A breaker that restarts, a breaker not yet started and a socket that reconnects all leave the rest exactly as it was. Removing the instance from the configuration deletes it. A reply to a request sent before the instance was added, or added again, changes nothing, and neither does a reply that arrives after it was removed.
6. **Transports and probes.** WebSocket, HTTP, head checks and probes share the same classifier, the same decision and the same kind of stored rest. HTTP and WebSocket rest separately, so a provider's other transport keeps serving. Head checks and scheduled probes are HTTP and use the HTTP rest. The probe a WebSocket read's timeout asks for goes over the WebSocket and uses that rest. An HTTP probe also counts any HTTP 403 as a refusal. A probe that times out is not a refusal and rests nothing. That other transport is still subject to its circuit: a WebSocket circuit that went half-open stays half-open until a WebSocket read succeeds, because no head check runs over WebSocket. The exception is a circuit a probe opened by finding the socket silent: the probes go on, waiting out any rest, and the first one answered or refused closes it.
7. **One store.** The rest for an instance and transport is kept in one place. Every profile, route, strategy, head check, probe schedule and dashboard reads that one store, so every profile sees a recovery at once.

## While a rest runs

The resting provider ranks after every provider that isn't resting, and it still serves when nothing else can. That is how a topped-up plan is found before its hour ends. Scheduled HTTP head checks skip a resting HTTP route, and the probe a read's timeout asks for skips a resting route on its own transport. Scheduled identity probes keep their own schedule and back off for at least 30 s after a capacity refusal.

Even spreading is a separate rule. For 10 s after a capacity refusal to a request sent through the request pipeline on a profile's chain, `balanced_fast` spreads reads evenly over the quick providers that aren't resting. "Quick" is measured from the quickest provider that isn't resting on that transport, or from the quickest of all when every one rests. A probe's refusal starts no spreading.

## Faults these rules rule out

The rest simulation stages the conditions for each of these and fails when a read it makes shows one:

1. A rest that never ends.
2. An answer already in flight ends a rest, because its send time is reckoned from when the reply arrived or compared in a different unit from `from`.
3. A refusal is dropped because no breaker is running.
4. A rest from an earlier breaker lifetime blocks the new breaker's rest.
5. WebSocket refusals follow a different rule from HTTP ones.
6. An hour's used-up rest is gone within a second: a head check that started before a probe's refusal, but whose bytes left after it, is answered and ends the hour, because its send time is reckoned from when its reply arrived instead of taken when its request started.
7. One burst of refusals doubles the rest more than once.
8. An instance removed and added again at the same URL inherits the old instance's rest, including one from a refusal still in flight when it was removed.

`test/integration/rest_simulation_test.exs` stages the rules against fake upstreams over HTTP and WebSocket, in families: the doubling schedule and its reset; answers already in flight when a refusal lands; one burst of late refusals; a probe refused while the breaker is stopped; a breaker restart under a read's rest and under a probe's rest; refusals after a restart; a used-up plan found by a probe, both in a new VM and with a head check held between its start and its send, and in a 200 reply; an instance removed and added again at the same URL, rested by a read, a probe, a probe while its breaker is stopped, or a read held across the removal and refused after the instance is added again; and two profiles sharing a provider. Each family draws its sizes and waits from the ExUnit seed and checks every read it makes against the rules: among them, a request that started at or before `from` never ends a rest. A failure prints the seed, the round and the values drawn, which is enough to run it again. `REST_SIM_ROUNDS` sets how many rounds each family runs.
