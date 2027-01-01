# Log verification

`verify_logs` is set per chain of a profile. It is `off` by default, and no bundled profile sets another level. `full` checks each answer before sending it, which can hold the answer up to 500 ms. [`after`](#answer-first-check-afterwards) sends each answer first and checks it afterwards. [`light`](#the-light-level) looks for a newest block whose logs the provider left out, using only headers Lasso already has, and verifies nothing. The rest of this page, apart from the light level, describes the check itself; what it says about holding, refusing or replacing an answer, or reporting it `verified`, is only for `full`.

With `verify_logs: full`, Lasso checks a client `eth_getLogs` answer for one block, or a numbered range of one or two blocks, against those blocks' evidence. Wider ranges are never checked. The verdict is reported in `lasso_meta.log_check`.

## Words

- **Evidence**: a block's header, read from one provider and checked against the block hash, plus the block's receipts when they're needed, checked against the header's receipts root. When the header's bloom rules out the filter, an empty answer needs no receipts read, for reads by hash and by number alike; that verdict relies on the bloom matching the receipts.
- **Match**: every returned log is in the receipts, every receipt log the filter selects is returned, and each row names the block's hash. Which rows a filter selects, including for topics with trailing nulls, follows the [log filter check](ARCHITECTURE.md#log-filter-check). `transactionHash` isn't committed by the receipts, so it's outside the completeness claim. It must equal the entry at the row's `transactionIndex` in the `transactions` list that came with the header. When that list is missing, malformed or not as long as the receipts, an answer with rows that otherwise matches is unverified. Neither that answer nor one with a key repeated in a row normally replaces an answer already held, even when it also has rows Lasso can't check. The [exceptions](#limits) are disputes over a numbered block and recovery of a block one provider reported missing. An answer the receipts contradict is still refused.
- **Names a block**: a provider names the block at a height when its rows there carry that hash, or, for a height where its answer has no rows, its own header at that height has that hash.
- **Operator key**: Lasso's inference of who runs a provider, from the provider's URLs (below). A provider with no key counts as the answering provider's own operator, never as another.

## When an answer is verified

- **By block hash.** The caller named the block, so an answer with no logs is verified when it matches that block's evidence from any one provider, the answering one included. An answer with logs is verified only when that evidence is credited to an operator key other than the answering provider's: the block hash proves the logs but not their `transactionHash`, which would otherwise be only that provider's word. On its own evidence, it's served as a match, unverified. `evidence_basis` says whose evidence a verified answer rests on, `same_source` or `independent`.
- **By block number.** Lasso has to learn which block is at that height. The answer is verified when, at every height, it matches evidence credited to an operator key other than the answering provider's, and the answering provider names that same block. Evidence only under the answering provider's key leaves the answer unverified, even when a header under another key agrees.
- **Never verified:** a search by number that is pinned to a provider without failover, or on a chain with one provider; an answer served from a dispute that is still open; an answer whose own provider did not name its block in time.
- **A provider with no known operator never leads to `verified`,** whether it gives the answer or the evidence. The one exception is an answer with no logs to a search by block hash, which any provider's evidence can verify.
- **A request pinned to a provider** reads evidence only from that provider, and only where the profile's routes let it serve all three evidence methods. When they don't, Lasso sends no evidence request. A search by block hash can then still be checked, and verified, against a block Lasso already holds; without one, or by number, the answer is served unverified. A pin that allows failover may also read from any of its next three candidates those routes allow.
- **When routes are reloaded,** an evidence read already under way finishes on the old routes. A request with the same pin, failover setting, transport and exclusions can join it in its first 500 ms. Each provider gets up to 2 s, and if the first fails or runs out of time while a request still needs the block, the read asks one more. So a provider the new routes exclude can still be sent a new call, such as a receipts read, until the read ends, about 4 s after it began. Opening connections before the first provider's turn can add up to 500 ms. The joining request can cause that call itself, for example when only it needs the block's receipts. A request pinned without failover can reach only its own provider this way.
- The reply carries the finding for the answer actually served. Restoring the original also restores its finding.

`verified` means the logs match the block's evidence and two providers run by different operators, as far as their addresses show, named that block. When the caller named it by hash, answers with logs still rest on two such providers, and an empty answer may rest on one. It doesn't mean every provider was asked, or that the block is final.

It also doesn't show that the block is on the chain: `canonicality` is always `unverified`. For a read by number, compare `checked_blocks` with a node you trust if that matters. An empty answer may rest on the header's bloom instead of the receipts. `evidence_basis: independent` says who named the block; the receipts may have come from the answering provider, since the block hash proves them. The transaction hashes were compared with the list from the provider that named the block, which nothing proves.

**The same search by hash can read `verified` or not, depending on which provider answers.** A cached block keeps the credit of the provider it first came from. While it's cached, logs from that provider's operator are unverified, and the same logs from another operator are verified.

## When providers disagree

Only receipts prove logs wrong; a header never does. When an answer names a different block than its evidence, Lasso reads that block's receipts by hash and checks the answer against them. Unless they contradict it, it's served, unverified, once a provider of another operator names the same block, by its header or its rows. If any disputed block still lacks backing when the request ends, the request ends in the retryable dispute error. While the check remains enabled, an answer naming another block never replaces it, however many providers name that one.

- **Missing evidence.** A null header or null receipts, a header for another block, an error, a late read or no route to ask leave the rows unproven, not refused: reading at most two providers can't show that a block doesn't exist, and a null may only mean the provider is on another branch.
- **Every requested height.** In a range of two blocks, each block is judged on its own evidence, so while evidence is missing at one height, a contradiction at the other refuses the answer, rows naming another block there open a dispute, and a row Lasso can't read there holds the answer; only then does missing evidence leave it unverified. Rows there past the last receipt, or whose transaction hashes the header's list disagrees with, don't hold it. This holds for every check, not only during a dispute.
- **No rows where the evidence has logs.** An answer with no rows at a numbered height names no block there. If that height's receipts hold a matching log, either the answer left out the whole block, or it's right and the receipts belong to a block that was replaced. No header can tell the two apart, because it's read apart from the logs and may come from a node on another block. So when the first answer does this, Lasso serves neither side, asks no other provider for the logs, and ends the request in the retryable dispute error, even when other providers agree with either side. A later answer that does it, tried while another is held or in place of a `null`, is only refused, and the first is kept. In a range of two blocks this applies to each height by itself. An empty answer without such a conflict isn't an error. It doesn't apply to a request by block hash, where a missing log refuses the answer and another provider is tried, nor to a log missing from a block the answer has other rows in. It also applies to an answer held for another reason: if a later answer has rows at a height where the held one has none, and the two stay in dispute, the request ends in the same error. Rows the receipts prove wrong start no such conflict: that answer is refused and the next provider is tried. If the later answer's rows name two blocks at that height, though, it isn't refused, and the request ends in the error. One case is outside this rule. When the first provider isn't known to have reached the requested block and another provider has, an empty answer whose evidence is late or missing is asked again under the missing-block rule, as it is with the check off, and that provider's logs can then be served.
- **Backing by header.** For each disputed height, Lasso can seek a matching header by number from an eligible operator outside the answering and conflicting sources. Different heights can use different witnesses. A provider whose reads failed in the last ten seconds isn't asked.
- **Backing by another answer.** If the answer is held, a later logs answer from a known operator different from the held answer's can back it by naming every disputed hash, through its rows or, at a height where neither answer has any, its own header, unless the receipts in hand contradict it. Lasso serves that alternate unverified.

## Answer first, check afterwards

With `verify_logs: after`, Lasso sends the client its answer and checks it afterwards, as described above. The answer waits only while the check is started, never for evidence or a verdict, and is never replaced or refused, so **a wrong answer is still served**. What the check finds goes to you, not to the client: `log_check` says `verify_logs: "after"` with `completeness` and `log_contents` `unverified`, whether or not the answer is checked later.

- **What it reports.** `lasso_log_checks_total` counts verdicts per provider. An answer the receipts prove wrong also gets one warning in the log, with the provider, chain, profile, what's wrong (`missing`, `altered`, `extra` or `order`), whose evidence proved it, the hashes of the blocks it is wrong about and, where the log format prints it, the request ID. The filter is left out, since it can name your users' addresses.
- **What counts as proof.** Only receipts of the block the answer's rows name, or of the block the caller named by hash. Missing or late evidence, a replaced block, two providers on different blocks and an empty answer at a numbered block that has logs are all `unverified`: none is logged as wrong. So a provider that leaves out a numbered block's logs entirely isn't caught.
- **`verify_logs_sample: N`** checks one answer in N, drawn at random. It is 1 by default, which checks every answer. It applies only to `after`.
- **A short client timeout shortens the check.** The check gets the [client's timeout](API_REFERENCE.md#client-timeout) too, counted anew from when the check starts. 50 ms of it is kept in reserve, so a timeout below 550 ms leaves less than the usual 500 ms to wait for evidence, and more checks can end unverified. The answer already sent doesn't change.
- **What isn't checked.** A request pinned to a provider, an answer whose reply is over 2 MB, and an answer that comes while a node already runs 8 of these checks or can't start one. None waits in a queue. `lasso_log_checks_dropped_total` counts all but the pinned requests.
- **What the checks share.** A node makes at most 32 evidence fetches at once. Evidence reads count against your provider plans and take from the same limit on concurrent calls to a provider as your clients' requests, so near that limit a check can take a place a request wanted.

If a chain returns logs its receipts don't hold, an honest provider's answers can be proven "wrong" this way.

## The light level

A provider can answer for a block before it has indexed that block's logs, and leave them out without an error. With `verify_logs: light`, Lasso looks for that at the newest two heights of every `eth_getLogs` search, whatever its width, and at the block of a search by hash. It never fetches a header or receipts.

1. An answer with rows at those heights is served at once.
2. Where it has none, Lasso looks at the bloom of the header it holds for that block, from the `newHeads` feeds it already reads. With no header held, the answer is served at once. So it is when the held headers name two blocks at that height, whichever chain is longer, or when the one they name isn't on the newest chain Lasso has heard of.
3. If the bloom rules the filter out, the answer agrees with that header and is served at once. A bloom too full to tell is skipped: when chance alone would match the filter more than 1 time in 40, judged by the bits set and the number of values in the filter's shortest list.
4. If the bloom leaves room for a match, Lasso asks one provider of another operator for the same logs, once per request. It stops waiting for the second answer, and for the comparison of the two, 500 ms after it began to look at the first, or 50 ms before the request runs out of time if that comes first, as it can under a short [client timeout](API_REFERENCE.md#client-timeout). So a very large answer may be served without the comparison. That limit can't interrupt the first look itself: if the look takes longer, the first answer waits until it ends, and is then served without asking anyone.

When the first provider isn't known to have reached the searched block and another has, the missing-block rule asks about an empty answer, as it does with the check off, and `light` only reports. That question has the request's own deadline, so the reply can take longer than those 500 ms.

`light` asks instead only when Lasso already knows that the provider the rule would pick can't be sent the search now: it's rate limited, its circuit is open, or half-open with its one trial taken, Lasso has learned that it refuses `eth_getLogs`, or it doesn't take that range. If Lasso can't tell, for example because that provider's channel isn't open yet, the rule asks. Nor does Lasso notice that the provider's own request budget is spent: the rule then keeps its turn but sends nothing, and nobody is asked. If `light` finds nobody, or no provider is sent its question, the rule still runs. Once `light`'s question is sent, the rule doesn't run, so if that provider fails, the first answer is served. With the check off, Lasso would have tried the rate-limited provider, and might have found the logs. It tries such a provider last.

A provider on a half-open circuit whose trial is free stays the rule's to ask, as with the check off: the rule's question can close that circuit, and `light`'s can't. If the provider hangs, the reply takes until the request's deadline. That repeats: a WebSocket that sends heads but hangs on reads stays half-open, so each later search that finds the trial free waits out its deadline too, as with the check off. While one search has the trial, `light` asks somebody else for the others. If another request takes the trial just after Lasso looked, the first answer is served, as with the check off.

The second answer is served only when all of this holds. Otherwise, or when it's late or fails, the first is.

- It has every row of the first, unchanged.
- Each row it adds is at a height where the first had none, matches the filter, names the hash of the header held there, and has its address and topics in that header's bloom.
- It adds a row at a height Lasso asked about.
- When it arrives, each of those blocks is still on the newest chain Lasso has heard of, and no other block is held at that height. That isn't proof that the block wasn't replaced.
- Both providers and the header's have known operators. The second provider's is neither the first's nor the header's.

`light` never turns an answer into an error. The second question uses the request's own send limit, deadline, exclusions, pins and provider budgets. It goes only to a provider whose circuit is closed and that isn't rate limited. Lasso looks first among providers whose channel is already open. HTTP head polls usually open it before any search, but it can still be closed when those polls are off, or when profiles share the provider, since each poll uses only one profile's route. Only if that look finds nobody who can be asked does Lasso open HTTP channels, one at a time, in the request's order and within the same 500 ms, until one fits. The look can't see that a provider's own request budget is spent. If that turns out to be so for everyone Lasso found, with a channel already open or just opened, it opens no other, and `light` asks nobody. It never waits for a WebSocket to connect. The rate limit is checked while Lasso looks for that provider, not again at the send. If the providers are reloaded before it is sent, nobody is asked, and the missing-block rule may still run. A second provider cut off by the wait isn't marked down for it; a rate-limited one is left to rest as usual. A request pinned to a provider is never asked about elsewhere.

### What the reply says

`completeness` and `log_contents` stay `unverified`. A bloom can't show that a log exists, how many there are or what they hold. `log_check` adds:

| Field | Meaning |
|---|---|
| `verify_logs` | `light` |
| `bloom_check` | `not_needed`: rows at each height looked at. `agreed`: at every height looked at without rows, the bloom of the header named in `bloom_blocks` rules the filter out. `unchecked`: at least one height couldn't be judged. `gap`: a bloom leaves room for logs the served answer doesn't have. `replaced`: the second answer is the one served. |
| `bloom_reason` | For `unchecked`, why, at the newest such height: for example `no_header`, `contested` or `bloom_full`. For `gap`, why the first answer stands, such as `same_answer`, `no_answer` or `no_candidate`. |
| `bloom_blocks` | Up to 4 of the blocks this is about, each with its `number`, `hash` and `header_provider`. For `unchecked`, those that did agree. The provider is null when the header came from one outside the request's profile. |

A `gap` isn't proof of a missing log: the bloom may have matched by chance. `agreed` isn't proof of a complete answer: it means the answer agrees with the headers named, and their hashes are there to compare with a node you trust.

### What it doesn't catch

- **Some of a block's logs missing.** A block the answer has any row in isn't looked at.
- **A gap with no header held.** Headers come only from `newHeads`, so a chain without a WebSocket provider has none. Lasso starts to keep them at the first answer it looks at, and keeps the last 64 of each provider. It goes on keeping them for that chain until it restarts, even after the level is turned off. A chain that falls asleep loses those it holds, unless an awake chain shares the upstream.
- **A block whose bloom is too full,** as busy chains' often are.
- **A height the answer spells somewhere else.** Lasso finds which heights have rows by looking for the block number anywhere in the answer, without decoding it. The same number under another key hides a gap at that height, and an unusual spelling of a block number can cost one second question.
- **A gap while a provider claims a far higher block.** Until that provider sends another head, no other block counts as on the newest chain, so nothing is asked or replaced.
- **A gap further back than the newest two heights,** or in a search with a tag such as `latest` as a bound.
- **A second provider that lies.** One that copies the held block's hash and invents a log the bloom leaves room for has its answer served.
- **What an added log says beyond its block, address and topics.** Its `transactionHash`, data and transaction index aren't compared with anything, so the hash can be wrong or missing. Its log index has to keep the rows in order without repeats, but isn't checked against the block. The reply says `log_contents: unverified`.
- **A false header.** If the only header held at a height is of a block that isn't on the chain, `light` can still say `agreed`.
- **A replaced block Lasso takes for a current one.** The newest chain it has heard of can end in a block that was replaced: when every provider it hears from is behind or disconnected, when one goes back to sending a block it had replaced, when the newer head can't be read, or when a header sent before the chain [fell asleep](CONFIGURATION.md#sleeping-chains) is handled only after the chain is asleep. It can also be wrong when the first provider has only HTTP and is already on the winning block, while every WebSocket feed is still on the old one: only `newHeads` count here, not heights learned over HTTP. If the second provider is on that block too, that block's logs replace a right empty answer. Compare the hash in `bloom_blocks` with a node you trust if that matters.

## Operator keys

The host is first put into one normal form: lower case, without a trailing dot, without its port. Then the key is **a known vendor's domain, else the host's last two labels; an IP address is keyed by its value.** Every URL of a provider (`url`, `http_url`, `ws_url`) must give the same key, or the provider has none.

The known vendors are listed in `lib/lasso/core/selection/sibling_last.ex`. Each entry is a domain of exactly two labels, so adding one can only merge keys, for example when a vendor uses several domains. It can never split one operator into two.

A host that can't be normalized safely gets no key: a non-ASCII host, a host part containing `%` (an IPv6 zone), and a numeric host that only a loose IP parser accepts. Such a provider still serves requests and counts as the answering provider's own operator, so its answers are never verified by number, its answers with logs are never verified by hash, and it confirms no one.

| Host form | Example | Key |
|---|---|---|
| Name | `rpc.x.org` | `x.org` |
| Subdomains | `a.rpc.x.org`, `b.x.org` | `x.org` |
| Letter case, trailing dot | `RPC.X.ORG.` | `x.org` |
| Any port | `rpc.x.org:8545`, `rpc.x.org:443` | `x.org` |
| Two-label public suffix | `x.co.uk`, `y.co.uk` | `co.uk`, so both share one key |
| Known vendor | `eth-mainnet.g.alchemy.com`, `arb.alchemy.com.` | `alchemy.com` |
| Single label | `http://node:8545`, `ws://node:8546` | `node` |
| IPv4 | `127.0.0.1`, `127.0.0.1.`, `127.0.0.1:8546` | `::ffff:127.0.0.1` |
| IPv4 written as IPv6 | `[::ffff:127.0.0.1]` | `::ffff:127.0.0.1` |
| IPv6 spellings | `[::1]`, `[0:0:0:0:0:0:0:1]` | `::1` |
| Loose IPv4 forms | `127.1`, `2130706433`, `0x7f.0.0.1`, `0177.0.0.1` | none |
| IPv6 with a zone | `[fe80::1%25eth0]` | none |
| Non-ASCII name | `bücher.example` | none |
| ASCII form of that name | `xn--bcher-kva.example` | `xn--bcher-kva.example` |
| IP against name | `127.0.0.1`, `localhost` | two different keys |
| Mixed URLs in one provider | `url` on `a.org`, `ws_url` on `b.org` | none |
| No URL, or a URL with no host | | none |

Changing only the port cannot create a second operator key. Two nodes on one machine, or test providers on `localhost` at several ports, share one key; give each operator its own host.

## Limits

- **Two names for one machine.** An IP address and a host name, or two host names, for one node get different inferred operator keys. List a node once.
- **One node operator behind two providers.** Two providers that take their answers from the same node operator, under unrelated domains, get different inferred operator keys. Lasso can't see that.
- **Two keys on the same wrong block.** Lasso stops asking once providers under two keys name the same block, so an honest third provider that holds another block isn't heard and the answer is verified. This is most likely near the tip, where two providers can both be on a block that is later replaced. The same happens if two operators invent the same block. If its header and receipts are consistent, `completeness` and `log_contents` are `verified` and describe the invented block. If its bloom is false, an empty answer can be `verified` although that block's receipts hold matching logs.
- **Two operators with the same wrong transaction hash.** Nothing proves a `transactionHash`, so it is compared with the list that came with the block's header, which for a search by block hash may be cached. When that list is wrong, a right answer differs from it and is held, and a second operator returning the same wrong hashes can replace it, by number or by hash. That answer is served unverified, for the reason the code calls `sources_disagree`. The reply doesn't name the reason, and `lasso_log_checks_total` counts that answer as `matched`, since its own check was.
- **Wrong transaction hashes during a dispute.** When providers name different blocks at a height, Lasso looks for a provider of another operator to name the same block, not for right transaction hashes. So a later answer whose hashes are wrong, have no list to compare with, or sit beside a repeated key can be served in place of the held one, unverified. That happens when it names the held answer's block and so backs it, or when its own block is the disputed one and another operator's header names that block too. One provider with wrong hashes is enough for this, if another is on a different block. The receipts still have to leave its logs uncontradicted.
- **Blocks replaced later.** Verified describes the block the providers named during the request, not a final one.
- **Logs outside receipts.** Completeness covers the logs the receipts commit to. Some chains return logs outside them, and Lasso can't tell when those are missing.
- **A repeated key beside rows Lasso can't check.** A first answer with a key repeated in a row is normally held while other providers are tried. When it also has a row that only the header's bloom judges, it's served at once, unverified. While Lasso is trying other providers after one reported the block missing, an answer with a repeated key is served the same way if it also has a row past the last receipt.
- **No transaction list while a missing block is recovered.** After one provider reported the block missing, an answer whose transaction hashes have no list to compare with can replace a held empty one, unverified.
- **An invented row after one Lasso can't check.** In a range of two blocks, one block's bloom can rule the filter out. A row invented there normally makes Lasso read that block's receipts, which refute it. When a row past the other block's last receipt comes before it in the answer, those receipts aren't read, and the answer can be served, unverified, with the invented row.

## Costs of turning it on

- One provider on a wrong block can turn a request into the retryable dispute error, even when every other provider agrees. That happens when it answers first and, on a chain with two operator keys, wherever it answers. Under a strategy that always asks the same provider first, such as `priority`, a retry fails too, for as long as that provider stays wrong.
- A provider whose header read errs or runs late adds up to the 500 ms wait to one empty answer that matches the receipts. For the next ten seconds it isn't asked to name its blocks for such answers, so they're served unverified, without that wait. That's the same ten-second record that already puts the provider last for evidence fetches and skips it for cross-checks. A provider late on one read in 50 still has about 96% of its empty answers verified at one empty answer every ten seconds, 82% at one a second and 35% at ten a second. One that is always late costs the wait every ten seconds, to each empty answer that arrives while its marking read is out.
- **A short client timeout leaves less time to check.** The wait for evidence is part of the request's time. It ends after 500 ms, or 50 ms before the request runs out of time if that comes first. Under a short [client timeout](API_REFERENCE.md#client-timeout), much of that time may have gone on getting the answer, so evidence comes too late more often. The answer is then served unverified, even if it's wrong, or the request ends in the retryable dispute error if providers have already named different blocks. When a timeout below the method's own cuts a provider's header read short, that doesn't start the ten seconds above, so the next such answer can wait for that provider again.
- **A whole block's logs left out is an error, not repaired.** Lasso can't tell that answer from a right empty one, so it doesn't fetch the logs elsewhere. A retry can reach the same provider and fail the same way: under `priority` it does for as long as that provider leaves them out, or is behind and answers `[]` for a block it doesn't have yet. The error also reaches callers whose empty answer was right, when the provider that supplied the evidence is on a replaced block or invented one. A caller that needs the logs can ask by `blockHash`, where Lasso does replace such an answer.
- In the measured dispute cases, Lasso made 4 to 6 evidence calls and 2 to 3 `eth_getLogs` calls, compared with 2 evidence calls and 1 `eth_getLogs` call in the baseline. The request spends at most 500 ms waiting for evidence. Alternate logs calls use the request's remaining send budget and deadline.
- A node makes at most 32 evidence fetches at once, counting each header read made for one answer. When all are in use, a header an answer needs isn't read, so the answer stays unverified, or ends in the retryable dispute error if providers have already named different blocks.
- Evidence reads count against provider plans, and never go to a provider with a `request_budget`.
