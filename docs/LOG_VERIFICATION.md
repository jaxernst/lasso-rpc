# Log verification

With `verify_logs: full`, Lasso checks a client `eth_getLogs` answer for one block, or a numbered range of one or two blocks, against those blocks' headers and receipts. Wider ranges are never checked. One pure decision in `lib/lasso_core/log_evidence.ex` judges the answer; the shell reads the evidence, credits each read to the provider that served it, and reports the verdict in `lasso_meta.log_check`.

## Words

- **Evidence**: a block's header and receipts, read from one provider. The receipts must hash to the header's receipts root, and the header to the block hash.
- **Match**: every returned log is in the receipts, every receipt log the filter selects is returned, and each row names the block's hash.
- **Names a block**: a provider names the block at a height when its rows there carry that hash, or, for a height where its answer has no rows, its own header at that height has that hash.
- **Operator**: who runs a provider, as Lasso infers it from the provider's URLs (below). A provider whose operator is unknown counts as the answering provider's own operator, never as another.

## When an answer is verified

- **By block hash.** The caller named the block. The answer is verified when it matches that block's evidence, from any one provider, the answering one included. The hash binds the evidence, so no second operator is needed (`evidence_basis: same_source`).
- **By block number.** Lasso has to learn which block is at that height. The answer is verified when, at every height, it matches evidence credited to a known operator other than the answering provider's, and the answering provider names that same block. Evidence only from the answering provider's operator leaves the answer unverified, even when another operator's header agrees. A header bloom that rules out the filter can establish an empty answer without a receipts read.
- **Never verified:** a pinned request or a chain with one provider, by number; an answer served after providers named different blocks at one height; an answer whose own provider did not name its block in time.
- An answer served by recovery from a missing block keeps the original answer's verdict, never a better one.

`verified` means the logs match the block's receipts and two providers named that block, or the caller named it by hash. It doesn't mean every provider was asked, or that the block is final.

## Which pairs of providers count as two operators

The rule: **a known vendor's domain, else the host's last two labels, with an IP address kept whole.** Every URL of a provider (`url`, `http_url`, `ws_url`) must give the same key, or its operator is unknown. "Today" is the code at this branch; "Rule" is what the page proposes.

| Form | Example pair | Today | Rule |
|---|---|---|---|
| Same host | `https://rpc.x.org`, `https://rpc.x.org` | one | one |
| Trailing dot | `rpc.x.org`, `rpc.x.org.` | **two** | one |
| Letter case | `RPC.X.ORG`, `rpc.x.org` | one | one |
| Explicit default port | `https://rpc.x.org:443`, `https://rpc.x.org` | one | one |
| Other ports, named host | `rpc.x.org:8443`, `rpc.x.org:8545` | one | one |
| Subdomains | `a.rpc.x.org`, `b.x.org` | one (`x.org`) | one |
| Two-label public suffix | `x.co.uk`, `y.co.uk` | one (`co.uk`) | one (errs towards the same) |
| Known vendor | `eth-mainnet.g.alchemy.com`, `arb.alchemy.com` | one | one |
| Known vendor, trailing dot | `alchemy.com.`, `alchemy.com` | **two** | one |
| IP spellings | `127.0.0.1`, `2130706433`, `127.1`, `0x7f.0.0.1`, `127.0.0.1.` | **five** | one |
| IPv6 spellings | `[::1]`, `[0:0:0:0:0:0:0:1]` | **two** | one |
| IPv4 written as IPv6 | `[::ffff:127.0.0.1]`, `127.0.0.1` | **two** | one |
| IP against name | `127.0.0.1`, `localhost` | two | two (a stated limit) |
| Single-label host, other ports | `http://node:8545`, `http://node:8546` | **two** | one (proposed below) |
| Single-label host, default port | `http://node`, `http://node:80` | one | one |
| IP, other ports | `127.0.0.1:8545`, `127.0.0.1:8546` | one | one |
| Internationalised name | `bücher.example`, `xn--bcher-kva.example` | **two** | two (list a node once) |
| Mixed URLs in one provider | `url` on `a.org`, `ws_url` on `b.org` | unknown | unknown |
| No URL, or a URL with no host | | unknown | unknown |

**Proposed for single-label hosts: ignore the port, as for every other host.** Today `node:8545` and `node:8546` are two operators while `127.0.0.1:8545` and `127.0.0.1:8546` are one. Ignoring it everywhere makes one machine on two ports one operator, so Lasso may leave an answer unverified but never verifies a machine against itself. Someone who runs two nodes on one machine loses verification by number between them. Every test fleet that runs its fake providers as `localhost` on several ports, this repository's and the indexer harness's, needs a distinct host per operator. A provider configured with `http://node:8545` and `ws://node:8546` also has an unknown operator today, and would have a known one under that rule.

The internationalised pair stays two: making it one needs IDNA mapping, more than a few lines. The docs' "list a node once" covers it.

## Decision points

Each place where the code decides, and what it does when its input is missing, late, failed or unclear. In every case the answer can only become less trusted.

| Place | Decides | When the input is missing, late, failed or unclear |
|---|---|---|
| `finding` | the evidence's operator against the answerer's | no source, or no key: counted as the answerer's own |
| `independent?` | another known operator | unknown on either side: not independent |
| `own?` | the evidence is the answerer's own | unknown instance or key: own |
| `instance_operator` | the key from the catalog | instance not found: unknown, so own |
| `SiblingLast.operator` | one key over every URL | no URL, mixed keys or no host: unknown |
| `host_operator` | host to key | no host: unknown. Spellings: the table above |
| `other_route` | a third witness | none of a distinct known operator: no witness |
| `confirm` | conviction through the answerer's header | no answer from a route that isn't the answerer's: unconfirmed |
| `compare`, `read_hash`, `outcome` | a header against a hash | unavailable: absent; timeout, no hash or a bad number: no answer, or another block |
| `vouched` | a match on the answerer's own evidence | any own block: `own_evidence`, unverified |
| `named` | the answerer names each block | anything but the same hash, a missing evidence hash included: unnamed |
| `cross_check`, `read` | a header from another operator | failed or late: none, so `own_evidence` |
| `settle` | the order of the steps | every side path ends contested or refused |
| `third_agrees?` | a third operator breaks a tie | none: no tie broken |
| `read_done` | cache credit by number | credited to the route that named the hash |
| `cached` | a cache hit by hash | by number: a miss |
| `take` | evidence arriving | a crashed or unverified read: unverified |
| `judge_side` | a side's rows | unreadable: `unreadable_answer` |
| `names_blocks?` | the answerer can serve headers | no: no route, so unnamed |
| runner `disputed?`, `trusted?`, `serving` | whether a replacement may be trusted | unconfirmed counts as disputed |
| runner serve, hold or refuse | the outcome | anything not complete and trusted is held or marked |
| runner `contested`, `second_side` | disputes | contested or refused |
| runner `replaced` | a replacement after disagreement | marked contested |
| runner `past` | logs beyond the receipts | `beyond_receipts` |
| runner `finish` | a held original, recovery | the original's finding is restored, never upgraded |
| core `confirmed` | outcomes to a verdict | any no-answer: unconfirmed; any other block: `sources_disagree` |
| core `answer_named` | every block named | otherwise unnamed |
| core `finding`, `basis` | the basis | no sources: none; any own: `same_source` |
| core `facts` | `verified` in metadata | only a match with a basis other than none |
| core `judge`, `to_confirm`, `unnamed`, `named`, `names_side?` | coverage and naming | a missing block: unverified |
| `LogProof.bloom` | a bloom rules a block out | only a zero bloom with the empty receipts root, or a definite miss |
| `LogProof.compare`, `read_row`, `other_block`, `tally` | rows against receipts | a missing hash or index: malformed; an extra block: contradicted |

## Limits

- **Two names for one machine.** An IP address and a host name, or two host names, for one node count as two operators. List a node once.
- **One node operator behind two providers.** Two providers that take their answers from the same node operator, under unrelated domains, count as two. Lasso can't see that.
- **Two operators on the same wrong block.** Lasso stops asking once two operators name the same block, so an honest third provider that holds another block isn't heard and the answer is verified. This is most likely near the tip, where two providers can both be on a block that is later replaced.
- **Blocks replaced later.** Verified describes the block the providers named during the request, not a final one.
- **Logs outside receipts.** Completeness covers the logs the header commits to. Some chains return logs outside it, and Lasso can't tell when those are missing.

## Costs of turning it on

- One faulty operator on a chain with two can turn an answer that `off` would serve into the retryable dispute error.
- A provider whose header read is slow adds up to the 500 ms wait to each empty answer it gives.
- Evidence reads count against provider plans, and never go to a provider with a `request_budget`.
