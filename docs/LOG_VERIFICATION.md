# Log verification

`verify_logs` is set per chain of a profile. It is `off` by default, and no bundled profile sets another level. `full` checks each answer before sending it, which can hold the answer up to 500 ms. [`after`](#answer-first-check-afterwards) sends each answer first and checks it afterwards. The rest of this page describes the check itself; what it says about holding, refusing or replacing an answer, or reporting it `verified`, is only for `full`.

With `verify_logs: full`, Lasso checks a client `eth_getLogs` answer for one block, or a numbered range of one or two blocks, against those blocks' evidence. Wider ranges are never checked. The verdict is reported in `lasso_meta.log_check`.

## Words

- **Evidence**: a block's header, read from one provider and checked against the block hash, plus the block's receipts when they're needed, checked against the header's receipts root. When the header's bloom rules out the filter, an empty answer needs no receipts read, for reads by hash and by number alike; that verdict relies on the bloom matching the receipts.
- **Match**: every returned log is in the receipts, every receipt log the filter selects is returned, and each row names the block's hash. Which rows a filter selects, including for topics with trailing nulls, follows the [log filter check](ARCHITECTURE.md#log-filter-check). `transactionHash` isn't committed by the receipts, so it's outside the completeness claim. It must equal the entry at the row's `transactionIndex` in the `transactions` list that came with the header. When that list is missing, malformed or not as long as the receipts, an answer with rows that otherwise matches is unverified. Neither that answer nor one with a key repeated in a row replaces an answer already held, even when it also has rows Lasso can't check. In a dispute over a numbered block, though, such an answer from another operator can back the held answer's block, and is then served, unverified. One the receipts contradict is still refused.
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
- **Blocks replaced later.** Verified describes the block the providers named during the request, not a final one.
- **Logs outside receipts.** Completeness covers the logs the receipts commit to. Some chains return logs outside them, and Lasso can't tell when those are missing.
- **A repeated key beside rows Lasso can't check.** An answer with a key repeated in a row is normally held while other providers are tried. When it also has a row that only the header's bloom judges, it's served at once, unverified. While Lasso is trying other providers after one reported the block missing, a row past the last receipt has the same effect.

## Costs of turning it on

- One provider on a wrong block can turn a request into the retryable dispute error, even when every other provider agrees. That happens when it answers first and, on a chain with two operator keys, wherever it answers. Under a strategy that always asks the same provider first, such as `priority`, a retry fails too, for as long as that provider stays wrong.
- A provider whose header read errs or runs late adds up to the 500 ms wait to one empty answer that matches the receipts. For the next ten seconds it isn't asked to name its blocks for such answers, so they're served unverified, without that wait. That's the same ten-second record that already puts the provider last for evidence fetches and skips it for cross-checks. A provider late on one read in 50 still has about 96% of its empty answers verified at one empty answer every ten seconds, 82% at one a second and 35% at ten a second. One that is always late costs the wait every ten seconds, to each empty answer that arrives while its marking read is out.
- **A short client timeout leaves less time to check.** The wait for evidence is part of the request's time. It ends after 500 ms, or 50 ms before the request runs out of time if that comes first. Under a short [client timeout](API_REFERENCE.md#client-timeout), much of that time may have gone on getting the answer, so evidence comes too late more often. The answer is then served unverified, even if it's wrong, or the request ends in the retryable dispute error if providers have already named different blocks. When a timeout below the method's own cuts a provider's header read short, that doesn't start the ten seconds above, so the next such answer can wait for that provider again.
- **A whole block's logs left out is an error, not repaired.** Lasso can't tell that answer from a right empty one, so it doesn't fetch the logs elsewhere. A retry can reach the same provider and fail the same way: under `priority` it does for as long as that provider leaves them out, or is behind and answers `[]` for a block it doesn't have yet. The error also reaches callers whose empty answer was right, when the provider that supplied the evidence is on a replaced block or invented one. A caller that needs the logs can ask by `blockHash`, where Lasso does replace such an answer.
- In the measured dispute cases, Lasso made 4 to 6 evidence calls and 2 to 3 `eth_getLogs` calls, compared with 2 evidence calls and 1 `eth_getLogs` call in the baseline. The request spends at most 500 ms waiting for evidence. Alternate logs calls use the request's remaining send budget and deadline.
- A node makes at most 32 evidence fetches at once, counting each header read made for one answer. When all are in use, a header an answer needs isn't read, so the answer stays unverified, or ends in the retryable dispute error if providers have already named different blocks.
- Evidence reads count against provider plans, and never go to a provider with a `request_budget`.
