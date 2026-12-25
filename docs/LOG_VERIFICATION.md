# Log verification

`verify_logs` is set per chain of a profile and is `off` by default; no bundled profile sets `full`.

With `verify_logs: full`, Lasso checks a client `eth_getLogs` answer for one block, or a numbered range of one or two blocks, against those blocks' evidence. Wider ranges are never checked. The verdict is reported in `lasso_meta.log_check`.

## Words

- **Evidence**: a block's header, read from one provider and checked against the block hash, plus the block's receipts when they're needed, checked against the header's receipts root. When the header's bloom rules out the filter, an empty answer needs no receipts read, for reads by hash and by number alike; that verdict relies on the bloom matching the receipts.
- **Match**: every returned log is in the receipts, every receipt log the filter selects is returned, and each row names the block's hash. Which rows a filter selects, including for topics with trailing nulls, follows the [log filter check](ARCHITECTURE.md#log-filter-check). `transactionHash` isn't committed by the receipts, so it's outside the completeness claim.
- **Names a block**: a provider names the block at a height when its rows there carry that hash, or, for a height where its answer has no rows, its own header at that height has that hash.
- **Operator key**: Lasso's inference of who runs a provider, from the provider's URLs (below). A provider with no key counts as the answering provider's own operator, never as another.

## When an answer is verified

- **By block hash.** The caller named the block. The answer is verified when it matches that block's evidence from any one provider, the answering one included. The hash removes the need for a second key; `evidence_basis` still says whose evidence it was, `same_source` or `independent`.
- **By block number.** Lasso has to learn which block is at that height. The answer is verified when, at every height, it matches evidence credited to an operator key other than the answering provider's, and the answering provider names that same block. Evidence only under the answering provider's key leaves the answer unverified, even when a header under another key agrees.
- **Never verified:** a pinned request or a chain with one provider, by number; an answer served after providers named different blocks at one height; an answer whose own provider did not name its block in time.
- **Blocks named differently.** No provider's header proves logs wrong; only receipts do. When an answer names another block than its evidence, that block's receipts are read by hash and judge it. A match is served unverified once a provider of another operator names that block too, by its header or its rows; until then no answer naming another block replaces it, however many providers name that one, and without such a provider the request ends in the retryable dispute error.
- The reply carries the finding for the answer actually served. Restoring the original also restores its finding.

`verified` means the logs match the block's receipts and two providers run by different operators, as far as their addresses show, named that block, or the caller named it by hash. It doesn't mean every provider was asked, or that the block is final.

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
- **Two keys on the same wrong block.** Lasso stops asking once providers under two keys name the same block, so an honest third provider that holds another block isn't heard and the answer is verified. This is most likely near the tip, where two providers can both be on a block that is later replaced.
- **Blocks replaced later.** Verified describes the block the providers named during the request, not a final one.
- **Logs outside receipts.** Completeness covers the logs the receipts commit to. Some chains return logs outside them, and Lasso can't tell when those are missing.

## Costs of turning it on

- One provider on a wrong block can turn a request into the retryable dispute error. When it answers first, that holds however many others agree; on a chain with two operator keys, it also holds when it answers second.
- A provider whose header read errs or runs late adds up to the 500 ms wait to one empty answer. For the next ten seconds it isn't asked to name its blocks, so its empty answers are served unverified, without that wait. That's the same ten-second record that already puts the provider last for evidence fetches and skips it for cross-checks. A provider late on one read in 50 still has about 96% of its empty answers verified at one empty answer every ten seconds, 82% at one a second and 35% at ten a second. One that is always late costs the wait every ten seconds, to each empty answer that arrives while its marking read is out.
- An answer naming another block than its evidence costs one more read of that block by hash, within the same 500 ms.
- Evidence reads count against provider plans, and never go to a provider with a `request_budget`.
