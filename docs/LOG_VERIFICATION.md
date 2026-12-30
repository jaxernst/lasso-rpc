# Log verification

`verify_logs` is set per chain of a profile and is `off` by default; no bundled profile sets `full`.

With `verify_logs: full`, Lasso checks a client `eth_getLogs` answer for one block, or a numbered range of one or two blocks, against those blocks' evidence. A numbered range of three or more blocks is compared with a second provider's answer instead, as [Wide ranges](#wide-ranges) says. The verdict is reported in `lasso_meta.log_check`.

## Words

- **Evidence**: a block's header, read from one provider and checked against the block hash, plus the block's receipts when they're needed, checked against the header's receipts root. When the header's bloom rules out the filter, an empty answer needs no receipts read, for reads by hash and by number alike; that verdict relies on the bloom matching the receipts.
- **Match**: every returned log is in the receipts, every receipt log the filter selects is returned, and each row names the block's hash. Which rows a filter selects, including for topics with trailing nulls, follows the [log filter check](ARCHITECTURE.md#log-filter-check). `transactionHash` isn't committed by the receipts, so it's outside the completeness claim.
- **Names a block**: a provider names the block at a height when its rows there carry that hash, or, for a height where its answer has no rows, its own header at that height has that hash.
- **Operator key**: Lasso's inference of who runs a provider, from the provider's URLs (below). A provider with no key counts as the answering provider's own operator, never as another.

## When an answer is verified

- **By block hash.** The caller named the block. The answer is verified when it matches that block's evidence from any one provider, the answering one included. The hash removes the need for a second key; `evidence_basis` still says whose evidence it was, `same_source` or `independent`.
- **By block number.** Lasso has to learn which block is at that height. The answer is verified when, at every height, it matches evidence credited to an operator key other than the answering provider's, and the answering provider names that same block. Evidence only under the answering provider's key leaves the answer unverified, even when a header under another key agrees.
- **Never verified:** a pinned request or a chain with one provider, by number; an answer served from a dispute that is still open; an answer whose own provider did not name its block in time.
- The reply carries the finding for the answer actually served. Restoring the original also restores its finding.

`verified` means the logs match the block's evidence and two providers run by different operators, as far as their addresses show, named that block, or the caller named it by hash. It doesn't mean every provider was asked, or that the block is final.

It also doesn't show that the block is on the chain: `canonicality` is always `unverified`. For a read by number, compare `checked_blocks` with a node you trust if that matters. An empty answer may rest on the header's bloom instead of the receipts. `evidence_basis: independent` says who named the block; the receipts may have come from the answering provider, since the block hash proves them.

## When providers disagree

Only a block's own evidence, its receipts and the header bound to them, proves logs wrong; a competing header never does. When an answer names a different block than its evidence, Lasso reads that block's receipts by hash and checks the answer against them. Unless they contradict it, it's served, unverified, once a provider of another operator names the same block, by its header or its rows. If any disputed block still lacks backing when the request ends, the request ends in the retryable dispute error. While the check remains enabled, an answer naming another block never replaces it, however many providers name that one.

- **Missing evidence.** A null header or null receipts, a header for another block, an error, a late read or no route to ask leave the rows unproven, not refused: reading at most two providers can't show that a block doesn't exist, and a null may only mean the provider is on another branch.
- **Every requested height.** In a range of two blocks, each block is judged on its own evidence, so while evidence is missing at one height, a contradiction at the other refuses the answer, rows naming another block there open a dispute, and a row Lasso can't read there holds the answer; only then does missing evidence leave it unverified. Rows there past the last receipt, or whose transaction hashes the receipts disagree with, don't hold it. This holds for every check, not only during a dispute.
- **No rows where the evidence has logs.** An answer with no rows at a numbered height names no block there. If that height's receipts hold a matching log, either the answer left out the whole block, or it's right and the receipts belong to a block that was replaced. No header can tell the two apart, because it's read apart from the logs and may come from a node on another block. So when the first answer does this, Lasso serves neither side, asks no other provider for the logs, and ends the request in the retryable dispute error, even when other providers agree with either side. A later answer that does it, tried while another is held or in place of a `null`, is only refused, and the first is kept. In a range of two blocks this applies to each height by itself. An empty answer without such a conflict isn't an error. It doesn't apply to a request by block hash, where a missing log refuses the answer and another provider is tried, nor to a log missing from a block the answer has other rows in. It also applies to an answer held for another reason: if a later answer has rows at a height where the held one has none, and the two stay in dispute, the request ends in the same error. Rows the receipts prove wrong start no such conflict: that answer is refused and the next provider is tried. If the later answer's rows name two blocks at that height, though, it isn't refused, and the request ends in the error. One case is outside this rule. When the first provider isn't known to have reached the requested block and another provider has, an empty answer whose evidence is late or missing is asked again under the missing-block rule, as it is with the check off, and that provider's logs can then be served.
- **Backing by header.** For each disputed height, Lasso can seek a matching header by number from an eligible operator outside the answering and conflicting sources. Different heights can use different witnesses. A provider whose reads failed in the last ten seconds isn't asked.
- **Backing by another answer.** If the answer is held, a later logs answer from a known operator different from the held answer's can back it by naming every disputed hash, through its rows or, at a height where neither answer has any, its own header, unless the receipts in hand contradict it. Lasso serves that alternate unverified.

## Wide ranges

Lasso tries to compare an eligible range with a provider whose inferred operator key differs from the answering provider's. A client's unpinned numbered range of three or more blocks, outside a batch, is eligible; it's repeated to that provider, the peer, and the two answers are compared block by block. [Wide log answer settlement](ARCHITECTURE.md#wide-log-answer-settlement) says how the peer is chosen and what is read. Equal answers are served marked `compared`. Agreement isn't proof: completeness and contents stay unverified for these ranges.

Where the answers differ, one whole answer has to win every known difference. At each of those blocks both answers must name the same block hash, and that block's receipts must match the winner and disprove the other. The winner is then served as `other_disproven`, whichever provider gave it. Anything else ends in the retryable dispute error, whichever provider answered first. Answers are never merged, and an answer the evidence disproved is never served. The peer is served in only one other case: the lane failed, `not_compared` with reason `lane_failed` or `deadline`.

- **Disproof.** Receipts disprove an answer whose rows name that block when a row disagrees with them, or when the answer leaves out logs they hold. A row that gives a block timestamp is also disproven when the timestamp disagrees with the checked header of the block it names, even when the receipts can't be read. A row Lasso can't read, such as one with no log index or with its data given twice, disproves the answer too, as do rows naming two blocks at one height. A timestamp under another spelling, such as `BlockTimestamp`, is checked too, and when a row gives more than one, each is held to the header. A block timestamp Lasso can't read only leaves the block unproven. A row whose transaction index is past the last receipt disproves nothing, and neither does a header by number, a block no provider produces or a read that failed or came late. Two honest providers whose clients send the same malformed field both count as disproven, and a retry gives the same error.
- **What always ends in the error.** The two answers name different blocks at a height. Only one has rows in a block. Each wins at a different block. One difference stays unproven, including rows past the receipts and any difference beyond the eight blocks a proof reads. No other provider's evidence changes this. The reason is `unsettled`, or `both_disproven` when evidence disproves both answers.
- **A block only one answer has rows in.** The other answer may have left the logs out, or be right about a block that replaced this one. Near the newest block, every provider's header can still name the replaced block, so no header tells the two apart, and neither answer replaces the other.
- **Behind.** One exception keeps the lane's rows, `not_compared` with reason `behind`: a finished check shows that the peer hasn't reached the blocks it lacks. The peer's only difference is a missing tail; the tracked head of the peer's instance, fresh when its attempt was sent, is below the first missing block; the peer's provider answered that it has no such block; and nothing the proof read says otherwise: no receipts that disprove the lane, no header that provider returned at or above that block, and none from the lane's provider that names another block than the lane's rows do. `not_compared_from` is that block. A null header or a lower head alone is no evidence of lag, since a block can also be missing from a branch; a null header without the lower head ends in the error with reason `header_gap`. A peer that hasn't reached a block can't show that the lane's rows there are on the chain. A lane that is itself behind, where the peer has rows, ends in the error.
- **An unfinished check.** Once the answers are known to differ, a check that is late, cut at its deadline or failed clears nothing, even if it had already disproven one answer. The reason is `proof_late` when it ran out of time.
- **Blocks the comparison couldn't read.** A row spelled in a way the comparison doesn't read leaves its block `unread`: no difference is known there. A difference that can still be read, such as another number of rows, counts as a known one. When every differing block is unread and the evidence disproves neither answer, the lane is served: `settled` when receipts matched both answers in every such block, and otherwise `not_compared` with reason `unread`. An answer that wins at another block must be matched by receipts at the unread ones too.
- **No comparison.** A large search beyond the limits of every other provider isn't checked: the one answer is served as it is, marked `not_compared`, and logs may be missing from it. The `reason` is `peer_params` when the other provider's configured limit is too small, so nothing is sent; `peer_range` when it refused with a range or size error Lasso answers with its own range advice; and `peer_failed` when it failed in any other way, including a refusal Lasso doesn't recognize or passes on in the provider's own words. A smaller range can be checked. A comparison that couldn't happen, with no eligible peer or a peer that was late, refused or failed, never fails the request: the answer at hand is served. The peer is always asked over HTTP, whichever transport answered first. An answer over a WebSocket larger than `:lasso, :log_quorum_max_bytes` (4 MiB by default) isn't read for comparison and is served `not_compared` with reason `too_large`.

`log_check.comparison` says what happened. `status` is `compared`, `settled`, `other_disproven` (the range's completeness is unverified) or `not_compared` with a `reason`: the ones above, `operator_unknown` when the lane's operator is unknown, or why no comparison happened, as [Prometheus](PROMETHEUS.md) lists. `peer` names the peer's provider, `differing_blocks` counts the blocks that differed, and `proven_blocks` counts those where the proof reached a finding for either side.

Costs of the wide check:

- When the newest block has just been replaced, a first answer with rows from the abandoned block can be served, as it is with the check off, when the peer is behind or holds the same block. The answer is then marked `not_compared` or `compared`. Reading further behind the newest block than the chain's reorgs reach avoids it.
- An answer that leaves out every log of a block becomes the retryable error instead of being repaired from the other provider, whichever of the two left them out. A provider that leaves out only some of a block's logs is still replaced, when that is so in every block where the answers differ. A retry can ask the same provider first and end the same way.
- A first provider that is a few blocks behind becomes the retryable error when the blocks it lacks hold matching logs. So does a second provider that lacks them, unless its newest block is known to be below them and it answers in time that it doesn't have the first. A null, late or refused header alone isn't enough.
- A right first answer becomes the retryable error when the second provider names another block, even if every other provider agrees with the first.
- More than eight blocks with missing or altered logs end in the retryable error, since Lasso checks at most eight and an answer has to win at every one. So does an answer that is wrong in one block when another block stays unproven.
- Two operators on the same wrong block agree, and the answer is served `compared`.
- Wide proofs on a node share eight slots for block evidence and sixteen for headers. A few slow disagreements on a node, four in our tests, send every other wide disagreement into the retryable error until they end. One-block checks have their own headers, but share their 32 evidence reads with these eight, so on a node with all 32 in use some one-block answers go unverified sooner.
- The check's reads use up each provider's rate allowance like any other read. When a provider refuses one with 429, ordinary reads try that provider last until its rest ends; with `priority`, they go to the next provider in the list, which may be a paid one.
- A proof reads its blocks side by side, but a block's receipts only after its header, and asks another provider when one fails, all within 500 ms and the request's deadline. When providers answer slowly, some disagreements end in the retryable error only because the check ran out of time, including ones where it had already disproven one answer.

## Operator keys

The host is first put into one normal form: lower case, without a trailing dot, without its port. Then the key is **a known vendor's domain, else the host's last two labels; an IP address is keyed by its value.** Every URL of a provider (`url`, `http_url`, `ws_url`) must give the same key, or the provider has none.

The known vendors are listed in `lib/lasso/core/selection/sibling_last.ex`. Each entry is a domain of exactly two labels, so adding one can only merge keys, for example when a vendor uses several domains. It can never split one operator into two.

A host that can't be normalized safely gets no key: a non-ASCII host, a host part containing `%` (an IPv6 zone), and a numeric host that only a loose IP parser accepts. Such a provider still serves requests, but its answers are never verified by number and it confirms no one.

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
- **Blocks replaced later.** Verified describes the block the providers named during the request, not a final one.
- **Logs outside receipts.** Completeness covers the logs the receipts commit to. Some chains return logs outside them, and Lasso can't tell when those are missing.

## Costs of turning it on

- One provider on a wrong block can turn a request into the retryable dispute error, even when every other provider agrees. That happens when it answers first and, on a chain with two operator keys, wherever it answers. Under a strategy that always asks the same provider first, such as `priority`, a retry fails too, for as long as that provider stays wrong.
- A provider whose header read errs or runs late adds up to the 500 ms wait to one empty answer that matches the receipts. For the next ten seconds it isn't asked to name its blocks for such answers, so they're served unverified, without that wait. That's the same ten-second record that already puts the provider last for evidence fetches and skips it for cross-checks. A provider late on one read in 50 still has about 96% of its empty answers verified at one empty answer every ten seconds, 82% at one a second and 35% at ten a second. One that is always late costs the wait every ten seconds, to each empty answer that arrives while its marking read is out.
- **A whole block's logs left out is an error, not repaired.** Lasso can't tell that answer from a right empty one, so it doesn't fetch the logs elsewhere. A retry can reach the same provider and fail the same way: under `priority` it does for as long as that provider leaves them out, or is behind and answers `[]` for a block it doesn't have yet. The error also reaches callers whose empty answer was right, when the provider that supplied the evidence is on a replaced block or invented one. A caller that needs the logs can ask by `blockHash`, where Lasso does replace such an answer.
- In the measured dispute cases, Lasso made 4 to 6 evidence calls and 2 to 3 `eth_getLogs` calls, compared with 2 evidence calls and 1 `eth_getLogs` call in the baseline. The request spends at most 500 ms waiting for evidence. Alternate logs calls use the request's remaining send budget and deadline.
- A node makes at most 32 evidence fetches at once, counting each header read made for one answer. A wide range's proof uses at most 8 of them, and up to 16 header reads of its own come on top. When all are in use, a header an answer needs isn't read, so the answer stays unverified, or ends in the retryable dispute error if providers have already named different blocks.
- Evidence reads count against provider plans, and never go to a provider with a `request_budget`.
