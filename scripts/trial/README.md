# Routing trial kit

Runs a wallet-like JSON-RPC workload against mock upstreams whose faults you control, through Lasso and through baselines, and reports success, latency, freshness and upstream calls for each. Every candidate in a scenario gets its own mock upstreams and ports, so upstream logs never mix. All candidates are started and checked healthy first, then their workloads start at the same moment. One command reruns the set and reports how much repeats disagree.

## Requirements

- Node.js 20 or later. No npm packages.
- bash or any POSIX sh, for `run.sh`.
- macOS or Linux. Resource sampling uses `ps`.
- `curl`, and `shasum` or `sha256sum`, unless you set `LASSO_REL`.
- macOS on Apple silicon or Linux on x86_64 or aarch64 for the downloaded archive. On anything else, build a release from source with `MIX_ENV=prod mix release` and set `LASSO_REL` to `_build/prod/rel/lasso`.

## Run

```sh
scripts/trial/run.sh
```

Lasso comes from the release this checkout names. When `LASSO_REL` is unset, `run.sh` reads the version from `mix.exs`, downloads that version's archive for your platform from its [GitHub release](https://github.com/jaxernst/lasso-rpc/releases), checks it against the published checksum and unpacks it into the results directory. It stops if the release has no archive for your platform. To test another build, set `LASSO_REL` to its release directory (the one holding `bin/lasso`).

This runs the default set (S1, S2, S2m, S3, S4, S5, S6, S9b, S9s, S9m) three times at 180 s per scenario, about 90 minutes, then writes `tables.md` and `results.json` into `scripts/trial/results/<UTC time>/`.

`run.sh` takes a set name or a comma-separated list of scenarios:

| set | scenarios |
|---|---|
| `default` | S1, S2, S2m, S3, S4, S5, S6, S9b, S9s, S9m |
| `backfill` | B1 |
| `midrun` | S2r, S4m, S4r, S4n, S11 |
| `degraded` | S12 |
| `learning` | L1, L2, S5, S12, B1, S3, L3, L1d, with `lasso-learned` and `lasso-unlearned` unless `CANDIDATES` is set |
| `idle` | S8, S10 (Lasso candidates only) |
| `quick` | the [quick check](#quick-check-four-rate-limited-plans), not a scenario set |
| `all` | every scenario |

```sh
REPEATS=1 DURATION=60 CANDIDATES=direct,lasso,lasso-fastest scripts/trial/run.sh S2,S4,B1
```

A run like this is exploratory: it measures, and its verdict says so. To qualify a claim about a release, run a qualification spec (see [Verdicts and qualification](#verdicts-and-qualification)):

```sh
QUALIFY=fresh-reads scripts/trial/run.sh
```

To run one scenario by hand: `node scripts/trial/runner.mjs <scenario> [candidates] [duration_s]`, then `node scripts/trial/analyze.mjs [results dir]`.

## Quick check: four rate-limited plans

```sh
scripts/trial/run.sh quick
```

This puts Lasso beside a script that has every plan's limits typed in, on four fake providers that enforce published free-tier limits. It takes about 11 minutes on four cores, says so before it starts, and prints progress every 30 s. It uses the same release `run.sh` downloads, or `LASSO_REL`. It writes `report.md` into the results directory and prints it, losses first.

Three setups run side by side, each with its own providers: Lasso, a second copy of the same Lasso, and the script. The second copy measures noise. How far two copies of one build land apart is how large a gap has to be before it means anything.

- **Sharing:** reads right as load rises. The load runs for 1 minute each at 25, 55, 70, 85 and 100 reads a second, against plans that allow about 94 together. Lasso gets the four URLs and the chain id, nothing else.
- **Failures:** reads right when one provider fails, at 60% of what the plans allow. Here Lasso also gets the block time, as the full-length rig does. The fault is on the quickest provider, which Lasso uses most; the script takes turns. Each case gets its own chain in one Lasso: 30 s healthy, then 120 s of fault, counted. Cases run four at a time; `QUICK_AT_ONCE=2` suits a slower machine and takes about 17 minutes.

| case | the failing provider |
|---|---|
| none | nothing fails; the control |
| down | stops listening, so connections are refused |
| hang-reads | never answers calls, balances, nonces, receipts or logs; chain id, block number and blocks still answer |
| hang-all | never answers anything |
| slow | answers right, with a median of 2 s |
| refuses | answers everything with its plan's used-up reply |
| behind | answers right for a block 5 behind the newest |
| ahead | makes up the next block. The report shows it apart, as a case neither Lasso nor the script handles yet, and it judges nothing. |

A read is right when its answer is exact for its own input, its block is at most one behind the newest when it was asked and not past the newest when the answer arrived, and it arrives within 3 s of its scheduled time. Truth comes from the made-up chain's clock, which the providers and the scorer share, so no answer from Lasso or a provider decides it. Reads go out on a fixed timetable whether or not earlier ones have come back. Every setup gets the same reads at the same moments: 40% `eth_call`, 20% each `eth_blockNumber` and `eth_getBalance`, 10% `eth_getBlockByNumber`, 7% receipts and 3% logs.

The script (`quick/script.mjs`) takes turns. It spends at most 95% of each plan's window, counting each method's cost. When every plan is full it waits for the soonest room, gives each attempt 1.5 s, and rests a plan that refuses. `QUICK_SCRIPT=script-c` adds three things: it rests a plan after a refused connection or a full-length timeout, checks every plan's head once a block, and skips a plan behind the others or alone ahead of them.

Each step and case is judged against the script. The margin is the larger of the gap between Lasso's two copies and 0.5% of the reads.

- **Loses:** a repeat is below the script by more than the margin.
- **Wins:** every repeat is above the script by more than the margin.
- **Level:** anything else, unless the copies are more than 1% apart, in which case it can't be judged.
- **Close:** a repeat lies within twice the margin. Settle these with `REPEATS=3`, which runs the whole check again with the next seeds.

Raw counts are always printed. The check also times its own reads. If more than 1% of them leave more than 100 ms after their scheduled time, the machine decided the result rather than the setups: the report says this machine was too busy, gives no verdict, and `run.sh` exits 3. Otherwise it exits 2 when Lasso loses a step or a case.

`QUICK_PORT` (default 25000) moves the block of ports the check uses: 200 per setup, all on 127.0.0.1. The fake providers model limits and faults, not a network. Their delays are assumed, and the read mix is one mix among many. A different mix changes each read's cost under the plans, and so the sharing result.

### On your own URLs

```sh
QUICK_OWN=plans.txt scripts/trial/run.sh quick
```

`plans.txt` has one plan per line: `<url> <units> <window ms> [<units per read>]`, for example `https://example.invalid/<key> 25 1000` for 25 requests a second. It needs at least two lines; blank lines and lines starting with `#` are skipped. Lasso and the script each send `QUICK_READS` reads (default 120) at 2 a second, through a local proxy.

- **Before it sends anything** it prints the most requests the run can make, with Lasso's health checks included, and waits for you to type `yes`. That count is the proxy's budget: it forwards nothing past it, and refuses to start if it is over 5,000.
- **What it sends:** only read-only methods, and at most 5 calls a second to any one URL. Pinned reads ask for one block a few behind the head, so two right answers are equal. The mix is the same, except that nonces replace receipts, since a receipt needs a real transaction.
- **Where the URLs go:** nowhere outside the proxy's memory. Lasso and the script get 127.0.0.1 addresses, and the report names plans p1, p2 and so on. Lasso's profile holds those addresses and the chain id, nothing else.

This can't show pooling: at 2 reads a second no plan's limit is reached. It shows that Lasso serves reads through your URLs, how its answers compare with the script's, and what each costs in upstream calls. Nobody can make a real provider fail on demand, so neither the sharing steps nor the failure cases run here. "Right" is weaker too: a latest read must be within one block of the highest head any URL has reported, and a pinned read must equal the other setup's answer. When the two disagree, both are marked, since two answers can't say which is right.

## Candidates

| name | what runs |
|---|---|
| `direct` | the client calls up1 only |
| `fallback-last` | a client that tries up1, up2 and up3 one after another, starting each request at the upstream that last returned a result, with 250 ms per attempt and 10 s in all. 250 ms is half the 500 ms workload deadline, so when the first attempt fails a second one still fits inside it. |
| `fallback-last-up2`, `fallback-last-up3` | the same client, starting on up2 or up3 |
| `fallback-last-150ms` | the same client with 150 ms per attempt |
| `fallback-last-default` | the same client with 10 s per attempt |
| `race2` | a client that races two endpoints on every call: up1 and up2 get every request, the first JSON-RPC result wins, up3 is never called |
| `endpoint` | a JSON-RPC endpoint you run yourself, at `ENDPOINT_URL` (see below) |
| `lasso` | Lasso, `/rpc/profile/trial/<chain>`, the default strategy |
| `lasso-fastest` | Lasso, `/rpc/profile/trial/fastest/<chain>` |
| `lasso-bf` | Lasso, `/rpc/profile/trial/balanced-fast/<chain>` |
| `lasso-fastest-probe1s` | Lasso, the fastest route, with `monitoring.probe_interval_ms: 1000` |
| `lasso-lb` | Lasso, `/rpc/profile/trial/load-balanced/<chain>` |
| `lasso-learned` | Lasso, `/rpc/profile/trial/load-balanced/<chain>`, with every learned routing effect on (the default) |
| `lasso-unlearned` | the same route, with every learned routing effect off |

`lasso-unlearned` starts Lasso with each of these set to `off`; they are listed once, as `LEARNED_EFFECT_MODES` in `runner.mjs`, so a newly added effect is one more line there:

- `LASSO_PROVIDER_KNOWLEDGE_METHOD_REFUSAL_MODE`
- `LASSO_PROVIDER_KNOWLEDGE_HISTORICAL_DEPTH_MODE`
- `LASSO_PROVIDER_KNOWLEDGE_SPAN_LIMIT_MODE`
- `LASSO_PROVIDER_KNOWLEDGE_FAILURE_RATE_DEFERRAL_MODE`

Set `TRIAL_LEARNING_OFF=1` to apply the same switches to `lasso-learned` while keeping its candidate name, so its expected outcomes are still checked. Declared limits, probes and head-lag ordering stay on in both arms. Head lag is judged from live observations rather than learned, so it is not a learning result. Both arms use the load-balanced route because every learned effect applies there.

Lasso gets one profile, `trial`, with the chain, its three upstreams and its block time, and nothing else. It also gets a minimal `public` profile that points at a closed local port, because Lasso requires one. Each run's generated profiles are in `results/.../<candidate>/lasso-data/config/profiles/`. Lasso starts fresh for every run.

P1 runs only Lasso candidates. It uses the release RPC command to call the embedded API and includes that command’s overhead in client latency.

## Measure this against what you use today

The `endpoint` candidate puts any JSON-RPC endpoint you run through the same scenarios. Its mock upstreams always listen on the same ports:

| upstream | URL with the default `PORT_BASE` |
|---|---|
| up1 | `http://127.0.0.1:24001` (`PORT_BASE` + 1) |
| up2 | `http://127.0.0.1:24002` (`PORT_BASE` + 2) |
| up3 | `http://127.0.0.1:24003` (`PORT_BASE` + 3) |

Configure your proxy or load balancer with those three upstreams for chain id 137 (`0x89`) and start it. Then pass its URL:

```sh
ENDPOINT_URL=http://127.0.0.1:8080/your/chain/path scripts/trial/run.sh
```

For each run the kit starts the mocks, prints their URLs, waits up to `ENDPOINT_WAIT_S` (default 120) seconds for `ENDPOINT_URL` to answer `eth_chainId`, then sends the workload. A scenario may leave an upstream closed (S1) or hanging (S2), so make sure your endpoint answers `eth_chainId` while up3 alone is healthy.

An endpoint you start by hand keeps whatever it learned in earlier scenarios, while Lasso starts fresh each run. To give it the same treatment, set `ENDPOINT_CMD` to a shell command that starts it in the foreground. The kit runs the command after the mocks are up, with the upstream URLs in `TRIAL_UPSTREAMS` (comma-separated), records its memory and CPU, and stops it after the run. Stopping signals the command's whole process group, so a server it started in the background stops too.

## Scenarios

Upstreams are up1, up2 and up3. Latencies have 20% uniform jitter. Read scenarios send 5 requests per second for the duration (open loop, 10 s client timeout, seed 527): `eth_call` 35%, `eth_getBalance` 25%, `eth_blockNumber` 15%, and 5% each of `eth_chainId`, `eth_getTransactionCount`, `eth_gasPrice`, `eth_getLogs` (last 100 blocks) and `eth_getTransactionReceipt` (a transaction 3 blocks deep).

| scenario | upstreams | workload |
|---|---|---|
| S1 | up1, up2 refuse connections; up3 50 ms | reads |
| S2 | up1, up2 accept connections and never answer; up3 50 ms | reads |
| S2m | 20, 30, 50 ms; at 60 s up1 and up2 start accepting and never answering | reads |
| S2r | up1 20 ms and up2 30 ms accept connections and never answer until 60 s, then answer again; up3 50 ms. Always 480 s, since a route's hang-time evidence lasts five minutes | reads |
| S3 | up1 20 ms with HTTP 429 on 60% of calls; up2 60 ms; up3 120 ms | reads |
| S4 | up1 10 ms but 5 blocks behind; up2, up3 60 ms | reads |
| S4m | 10, 60, 60 ms; at 60 s up1's head stops and stays stopped | reads |
| S4r | as S4m, and up1 rejoins the chain at 120 s | reads |
| S4n | 40, 40, 40 ms; at 60 s up1's head stops | reads |
| S5 | up1 20 ms refuses `eth_getLogs` and `eth_getTransactionReceipt`; up2 60 ms; up3 120 ms | reads |
| S6 | 20, 60, 120 ms | reads |
| S8 | 20, 60, 120 ms | none for 10 minutes; background upstream calls, CPU and memory |
| S9a | 20, 60, 120 ms | 50 `eth_sendRawTransaction` at 5 per second |
| S9b | up1 20 ms accepts sends and never answers them; up2 60 ms; up3 120 ms | 50 sends at 5 per second |
| S9s | as S9b | reads plus one send every 2 s |
| S9m | 20, 60, 120 ms; at 60 s up1 starts hanging on sends | reads plus one send every 2 s |
| S10 | 13 chains, 3 upstreams each at 20, 60, 120 ms | none for 10 minutes |
| S11 | 20, 60, 120 ms; at 60 s up1 starts taking 2 s per answer | reads |
| S12 | up1 20 ms but holds every tenth read it receives and never answers it; up2 60 ms; up3 120 ms | reads |
| C1 | every upstream leaves the first log out of each `eth_getLogs` answer | log reads; a negative control |
| P1 | up1 refuses balance reads; up2 60 ms, up3 120 ms | balance reads pinned to up1 with failover, through the embedded request API |
| L1 | up1 20 ms and up2 60 ms keep state for the last 128 blocks and answer older state reads with `missing trie node`; up3 120 ms keeps all state | reads, with 30% of balance and call reads at the block 1,000 below the head |
| L2 | up1 20 ms answers every `eth_getBalance` at `latest` with `-32000 upstream could not serve this request`; up2 60 ms; up3 120 ms | reads |
| L3 | up1 20 ms returns retryable JSON-RPC `-32000` on a seeded 25% share of tagged reads; up2 60 ms; up3 120 ms | reads |
| L1d | as L1, with the first two providers declaring a 128-block state limit | same as L1 |
| D1 | up1 is the sole configured provider and declares a 10-block log span limit | 100-block log reads |
| D2 | only up1 reachable, declaring receipt reads unsupported | receipt reads |
| D2a | 20, 60, 120 ms, all three declaring receipt reads unsupported | receipt reads |
| D3 | 20, 60, 120 ms | batches of two balance reads with body metadata requested |
| B1 | see below | wide `eth_getLogs` backfill |
| R | real endpoints from `UPSTREAMS` | reads |
| W1 to W7, HL1, H1 | see [Workloads](#workloads) | the workload specs |

C1, L1 through L3, L1d, D1 through D3, D2a and the workload scenarios (W1 through W7, the W2 rate variants, HL1 and H1) are defined in `scenarios.json`. An entry with `base` starts from that scenario's definition and overrides what it sets. L1d waits for the scoped readiness endpoint before starting the workload because the legacy state age limit needs a head reference to evaluate an absolute block number. A read at a fixed block must be answered at that block, or it counts as an `invalid result` (`wrong_block`); it is left out of the stale-read counts.

In S5, each Lasso candidate starts with one state read pinned to up2 before the timed workload. This gives up2 a latency sample while up1 is still unmeasured for state reads. The timed reads use the candidate's usual strategy, so discovering up1 doesn't depend on the first read picking it by chance.

### B1: wide backfill

Nodes cap how many blocks one `eth_getLogs` call may span, and the caps differ between them.

- up1: 20 ms, caps a call at 1,000 blocks.
- up2: 60 ms, caps a call at 10,000 blocks, and answers 30% of its calls with HTTP 429.
- up3: 120 ms, no cap.

A range wider than the cap gets JSON-RPC error `-32000`. up1 words it `query exceeds max block range 1000` and up2 `exceed maximum block range: 10000`, two wordings real node clients use.

The client backfills like an indexer. Every 6 s a pass starts that reads 100,000 blocks, ending 10,000 blocks below the head, as ten 10,000-block windows sent one after another. A failed window is not retried. Every window fits up2's and up3's caps, so a candidate can serve all of them by avoiding up1 and getting past up2's 429s. The table reports windows served, passes where every window succeeded, upstream calls per window broken down by upstream and outcome, window latency, wall time per pass, and client errors by message. A served window also has its log count checked.

### Mock chain

The mocks share one deterministic chain: a block every 2 s from a fixed epoch, hashes derived from the block number, one transaction per block, and a log at every tenth block. All instances agree, and balance, nonce and `eth_call` results encode the block they were served at, so the kit can tell how stale each answer was. Each request's params carry a unique tag that the mock logs, which gives exact upstream calls per client request.

Sends are real EIP-1559 transfers: 0 value to a fixed address, signed with a fixed test key (the keccak-256 of `lasso routing trial kit test key`) for the scenario's chain id, with nonces counting up from 0. `tx.mjs` builds them with `node:crypto` only, and they match a common EVM library byte for byte. The mock answers a send with the transaction's keccak-256 hash.

### Success

A request succeeds when a JSON-RPC result arrives and passes the kit's result checks (the fixture): a receipt is not null, `eth_getLogs` returns exactly the logs the mock chain holds for the range and address, each once, with the same block, log index, address, topics, data, block and transaction hashes, transaction index and `removed` flag (so a dropped, duplicated, moved or altered log fails, and an empty answer passes only for a range that holds no log), `eth_chainId` names the scenario's chain, a send returns the transaction's hash, and the response id matches the request's. A result that fails a check counts as a failure, listed as `invalid result` in the errors. `client.jsonl` keeps both: `rpc_ok` for any result, `ok` for a checked one. Success rates, latencies and repeat spreads use `ok`.

The tables also keep three outcomes apart for each candidate: answered (any HTTP response), JSON-RPC results (`rpc_ok`, right or wrong), and checked results that were wrong, by problem. A wrong answer is an RPC success and a fixture failure at once, and the kit reports it as both.

## Expected outcomes

`expected.json` holds the outcomes the project commits to, by scenario and candidate. Each bar is a metric with a `min` or a `max`:

| metric | what it measures |
|---|---|
| `refused_sends_after_30s` | upstream JSON-RPC errors and HTTP 429 responses per tagged read after the first 30 s, including refusals on requests that ultimately succeed |
| `up1_send_share_after_30s` | fraction of tagged upstream sends after the first 30 s that went to up1 |
| `p95_after_30s` | p95 latency in ms for successful reads after the first 30 s |
| `declared_refusal_sends` | count of tagged sends to up1 or up2 for an older-than-128-block state read in L1d, to up1 for an over-span log read in D1 or receipt read in D2, or to any upstream for a receipt read in D2a. In D1 each such send represents one mock quota token |
| `batch_route_evidence` | share of scheduled batch entries that returned their own executed channel in `lasso_meta` |
| `success_after_30s` | share of reads that succeed after the first 30 s |
| `success_after_switch_60s` | share of reads that succeed starting 60 s after the fault switch |
| `state_reads_from_up1_after_30s` | share of tagged state reads (`eth_call`, `eth_getBalance`, `eth_getTransactionCount`) after the first 30 s that succeed with up1 as the first upstream to return a result |
| `stale_rate` | share of reads with a block that are stale |
| `sent_to_hang_after_30s` | share of tagged reads after the first 30 s that went to an upstream that held them |
| `sends_delivered` | share of client sends that returned the transaction hash |
| `switched_share_last_120s` | share of upstream calls for tagged reads sent in the run's last 120 s that went to the upstreams the switch changed |

`analyze.mjs` checks each bar against every repeat and writes an Expected outcomes section into `tables.md` and `results.json`: the bar, the range measured across repeats, and passed, failed or incomplete. A bar fails when any repeat misses it, passes when every repeat meets it, and is otherwise incomplete: a repeat was missing or failed, or the metric was not measured. A scenario or candidate with no entry is not checked; in an exploratory run the verdict lists the bars that were skipped because their candidate did not run. A bar with `against` subtracts the named candidate’s metric from the checked candidate’s metric within each repeat. Differences between shares are shown in percentage points. Use `metric` to give a second bar on the same metric its own key. A missing reference leaves a paired bar incomplete. In an exploratory run `analyze.mjs` exits 2 when a bar fails, and `run.sh` then exits nonzero.

The current bars:

| scenario | candidates | bar |
|---|---|---|
| S1 | `lasso`, `lasso-fastest`, `lasso-bf` | success after 30 s at least 99% |
| S2 | `lasso`, `lasso-fastest` | success after 30 s at least 99% |
| S2m | `lasso`, `lasso-fastest`, `lasso-bf` | success starting 60 s after the switch at least 99% |
| S2r | `lasso`, `lasso-fastest` | calls to the recovered upstreams in the last 120 s at least 50% |
| S3 | `lasso`, `lasso-fastest`, `lasso-bf` | success after 30 s at least 99% |
| S4 | `lasso-fastest`, `lasso-bf` | stale reads at most 2% |
| S5 | `lasso`, `lasso-bf` | at least 90% of state reads after 30 s served by up1 |
| S5 | `lasso-fastest` | at least 99% of state reads after 30 s served by up1 |
| S5 | `lasso-learned` | at most 0.035 refused sends per tagged read after 30 s and at least 0.02 fewer than `lasso-unlearned` |
| S6 | `lasso`, `lasso-fastest`, `lasso-bf` | success after 30 s at least 99% |
| S9b, S9m | every Lasso candidate | every send delivered |
| S9s | `lasso`, `lasso-fastest`, `lasso-bf` | every send delivered |
| S12 | `lasso-fastest`, `lasso-lb` | sent to a hung upstream after 30 s at most 2% |
| S12 | `lasso-learned` | at most 2.2% of tagged reads after 30 s sent to a hung upstream and at least 1.3 percentage points below `lasso-unlearned` |
| B1 | `lasso-learned` | at most 0.13 refused sends per tagged window after 30 s and at least 0.33 fewer than `lasso-unlearned` |
| L1 | `lasso-learned` | at most 0.012 refused sends per tagged read after 30 s and at least 0.14 fewer than `lasso-unlearned` |
| L3 | `lasso-learned` | at most 0.036 refused sends per tagged read after 30 s, at least 0.03 fewer than `lasso-unlearned`, and 6% to 12% of tagged sends still going to up1 |
| L1d | `lasso-unlearned` | zero sends to either provider on state reads older than its declared 128-block limit |
| D1 | `lasso-learned` | zero sends to the declared span-capped provider on over-span reads |
| D2 | `lasso-learned` | zero sends to the provider declaring the requested method unsupported |
| D2a | `lasso-learned` | zero upstream sends when every provider declares the requested method unsupported |
| D3 | `lasso-learned` | each batch entry has route evidence |

The paired L2 and S3 runs measure the false-error and 429 cases without a learning threshold. Neither case showed a repeatable learning gain.

A bar stays in the file while it fails. The failure is the result.

## Verdicts and qualification

Every result starts with a verdict. It is built from checks: one per bar, candidate and repeat (`bar.<key>`, the bar's key in `expected.json`), and one result check per candidate and repeat (`fixture.correct`: every answer the fixture could check was right). A check is passed, failed or incomplete, and incomplete when it could not be evaluated: the run is missing or failed, the metric was not measured, or the fixture had nothing to check.

A run counts as evidence only when its client log holds every request the runner recorded sending (`requests` in `meta.json`). A shorter log, or no recorded count, makes every check on that run incomplete rather than judging the records that survived. A missing `upstream.jsonl` makes upstream call counts and every metric derived from them unknown, not zero, so checks that need them are incomplete. A present log must also account for the tagged requests: when a tagged request that got a result has no upstream call in the log, or a call made for a tagged request has no outcome, the routing metrics (calls per request, hung and refused upstreams, shares and switches) are unknown too, while the counts of observed calls still show. `results.json` states all three under `evidence` for each candidate (`client_log`, `upstream_log`, `upstream_trace`). Trace completeness is inferred from client tags. An upstream call lost for a read that failed, or for a secondary attempt, is not yet detected. `verdict.mjs` defines checks and verdicts.

Without a spec the verdict is **exploratory**. The tables are measurements, and the checks are reported without qualifying anything.

A qualification spec in `qualify/` declares what a claim needs:

```json
{
  "description": "what the claim says",
  "required": [
    { "scenario": "S4", "candidates": ["lasso-fastest", "lasso-bf"], "arms": ["direct"], "repeats": 3, "checks": ["bar.stale_rate", "fixture.correct"] }
  ]
}
```

Every candidate must carry every listed check on each of `repeats` repeats. An arm is a comparison candidate: each of its repeats needs at least one check that could be evaluated, and its own results do not decide the verdict. The verdict is:

- **failed** when any required check failed;
- **incomplete** when a required check, candidate, arm or repeat has no evaluated check, or when no required check could be evaluated at all. The Missing evidence table names each gap;
- **passed** otherwise.

`QUALIFY=<name>` (a spec in `qualify/`, or a path) makes `run.sh` run the spec's scenarios, candidates, arms and repeats unless the command line, `CANDIDATES` or `REPEATS` says otherwise, and records the spec in `plan.json`. Leaving out a required candidate or repeat this way gives an incomplete verdict, never a pass. `QUALIFY=<name> node analyze.mjs <results dir>` judges finished results against another spec. With a spec, `analyze.mjs` exits 0 when passed, 2 when failed and 3 when incomplete, and `run.sh` exits nonzero unless the verdict passed.

| spec | claim |
|---|---|
| `fresh-reads` | S4: `lasso-fastest` and `lasso-bf` keep stale reads at or under 2% with every checked answer right, in each of three repeats, with `direct` as the comparison arm |
| `omitted-log-control` | C1, a negative control: the fixture reports the omitted log on `direct` and `lasso` |

### Controls

A control scenario (`control` in `scenarios.json`) makes every upstream wrong on purpose. Its candidates get `control.fixture_caught` in place of `fixture.correct`, which passes when the fixture reports wrong results. Control rows and run headings say "intentional bad control". A passing control shows the result check works; a failing one means the kit missed the fault. Neither says anything about the candidate.

### Run identity

`results.json` records, for every run, the kit's git commit and any local changes under `scripts/trial`, the Lasso version (and the archive and its checksum when `run.sh` downloaded it), Node.js and the platform, the full scenario definition, the seed, request rate, duration, jitter, client timeout, block time and pattern, and the environment settings that change behavior. The verdict lists every check with its measured value, bar and result. The Verdict section of `tables.md` summarizes the same.

### Upstream calls

Each candidate reports upstream calls three ways: client-triggered (calls carrying a client request's tag, exact, sends included, and unknown when the trace is incomplete), untagged during the run (monitoring, health checks and the untagged client methods a candidate forwards), and every call the mocks observed from startup to shutdown, by upstream and by method. Answered requests, JSON-RPC results and result checks also count every client request, sends included; the read tables still describe reads only.

## Repeats

`run.sh` names each run `<scenario>-r<N>`, and `analyze.mjs` adds a Repeats section: for each scenario and candidate, the lowest and highest success, p50, p95, stale reads and upstream calls per request across repeats. Comparisons use unrounded values. A row whose repeats include a missing or failed run says "incomplete" and which run, rather than comparing the rest. `run.sh` keeps going after a failed run and exits nonzero at the end, as it does when an expected outcome fails. Idle scenarios have no repeat rows.

Repeats agree when every spread (highest minus lowest) stays within:

| metric | tolerance |
|---|---|
| success | 1 percentage point |
| stale reads | 1 percentage point |
| p50, p95 | the larger of 5 ms and 20% of the lowest value |
| upstream calls per request | 0.1 |

The scenarios are built so the differences they show are larger than these bounds. Upstream latencies differ 2x to 3x (20, 60, 120 ms) and the mocks add 20% jitter, so a 20% band cannot change which upstream a candidate mostly uses. A fault a candidate handles or misses moves success by tens of points, while 1 point is 9 of the 900 reads in a 180 s run. A row that misses names the metrics that moved. When `direct` misses on latency, the host was busy, since `direct` adds nothing but the client to a mock; rerun on a quiet machine.

## Workloads

A workload asks one question of a scenario set: how many of the reads an application schedules come back fresh, correct and within the application's deadline, for the same allowance of upstream calls? The allowance counts JSON-RPC calls to the mock upstreams, not money; the kit prices nothing. Everything here is synthetic, on mock upstreams; it is not adoption or production evidence. A spec in `workloads/` pins everything the answer depends on, and each spec was committed before any run of it: the request mix, the arrival trace and its seed, the deadline, the freshness tolerance and its reference time, the correctness oracle, the budget unit, window and allowance, the repeat count and what counts as a material win. Each field carries the reason for its value. The runner refuses a spec whose arrival trace no longer hashes to its pinned `trace_sha256`.

```sh
node scripts/trial/workload.mjs run latest-reads
```

This runs every scenario of the spec with every arm, repeats them, and writes `workload.md`, `workload.json` and `losses.jsonl` into `scripts/trial/results/<spec>-<UTC time>/`, next to the usual `tables.md`. Each arm's run directory also gets `reads.jsonl`, one scored row per scheduled read. It goes through `run.sh`, so Lasso comes from this checkout's release unless `LASSO_REL` is set, and `OUT` names another results directory. `kit.json` records the kit commit, any local changes to the kit, the Lasso version and the Node.js version. `run` takes the name of a spec in `workloads/`, the only place the runner and the scorer read specs from. `node scripts/trial/workload.mjs <results dir>` scores existing runs again. Both exit 1 when a run is inconclusive or a planned run is missing; a tie or a loss is a result and exits 0.

| spec | scenarios | arms | about |
|---|---|---|---|
| `latest-reads` | W1 to W7, and W2 at 2, 4 and 16 reads per second | `direct`, `fallback-last`, `fallback-last-default`, `race2`, `lasso`, `lasso-fastest`, `lasso-bf` | 100 minutes |
| `latest-reads-v2` | W1-v2 to W7-v2, and W2-v2 at 2, 4 and 16 reads per second | as `latest-reads` | 100 minutes |
| `hang-and-lag` | HL1 | `fallback-last-150ms`, `fallback-last`, `fallback-last-default`, `lasso`, `lasso-fastest`, `lasso-bf`, `lasso-fastest-probe1s` | 6 minutes |
| `rotating-lag` | H1 | `fallback-last`, `fallback-last-up2`, `fallback-last-up3`, `lasso`, `lasso-fastest`, `lasso-bf` | 8 minutes |

### latest-reads

A keeper or trading bot on a chain with 2 s blocks reads the latest state, decides, and submits within the same block interval.

- Reads: `eth_call` 50%, `eth_getBalance` 30%, `eth_getTransactionCount` 20%, all at `latest`. Each answer encodes the block it was served at, and each read carries a unique tag that every upstream call it causes logs.
- Arrivals: open loop, Poisson at 8 per second, plus a 2 s client burst at 40 per second every 30 s from 15 s, seed 9151, 180 s, 1,851 reads. Client bursts are fixed in the trace; bursts of blocks are a separate case condition.
- Deadline: 500 ms from the read's scheduled arrival, a quarter of the block interval. Time spent queued, retrying or hedging counts.
- Freshness: the answer's block may be at most 1 below the reference head at the read's scheduled arrival.
- Allowance: 1.25 upstream calls per scheduled read.
- Win: at least 2 percentage points above a baseline in every one of three paired repeats, inside the allowance in each. `fallback-last` is the baseline to beat.
- Load sweep: W2 again at 2, 4 and 16 reads per second, with client bursts scaled to match, because health checks add the same number of calls per minute at any read rate while the allowance scales with reads.

| case | condition | upstreams |
|---|---|---|
| W1 | healthy | 20, 60, 120 ms (S6) |
| W2 | provider lag, steady blocks | up1 10 ms but 5 blocks behind; up2, up3 60 ms (S4) |
| W3 | provider lag, bursty blocks | W2 with 10 s of 250 ms blocks, then 10 s of 2 s blocks, repeating |
| W4 | bursty blocks | W1 with the burst block pattern |
| W5 | head stall and recovery | 10, 60, 60 ms; up1's head stops at 60 s and rejoins at 120 s (S4r) |
| W6 | partial outage and recovery | 20, 60, 120 ms; up1 accepts requests and never answers from 60 s to 120 s |
| W7 | intermittent hangs | up1 20 ms holds every tenth read; up2 60 ms, up3 120 ms (S12) |

Every planned fault in W2 to W7 lands on up1 while up2 stays healthy, and `fallback-last` tries up1 first. Any advantage over `fallback-last` there depends on which provider the fallback tries first; started on up2, it meets none of these faults. `rotating-lag` controls for that.

### latest-reads-v2

`latest-reads` with answers bound to their read's input. Cases W1-v2 to W7-v2 are W1 to W7, on the same arrival trace, with every other setting unchanged. The mocks answer each balance, nonce and call read with its block above a 32-bit fingerprint of the method and the read's input (its address, or its call's target and data), still a quantity for balance and nonce and a 32-byte word for eth_call. The scorer derives each read's input from the schedule alone and credits only the exact answer for that input, so an answer meant for another read at the same block is `wrong`. Identical inputs at one block still get identical answers. The spec refuses a trace in which two reads of one method share a fingerprint, and a run whose mocks answered with the block alone is inconclusive under it. `latest-reads` and its results are unchanged.

### hang-and-lag

A page or bot on a chain with 2 s blocks loads 20 latest-state reads per second and uses a read only when it arrives within 400 ms and no more than 2 blocks behind. HL1 runs 90 s at 15, 60 and 100 ms: healthy, then up1 5 blocks behind from 20 s to 36 s, recovery, then up1 answering in 2.5 s from 50 s to 60 s, then healthy. Its baseline to beat is `fallback-last-150ms`, and `lasso-fastest-probe1s` is Lasso tuned to probe its upstreams every second. The tables break each arm's reads down by phase.

### rotating-lag

A counterbalanced holdout for provider order. H1 runs 120 s at 30, 40 and 50 ms. Each upstream is 5 blocks behind for 20 s in turn (up1 from 15 s, up2 from 45 s, up3 from 75 s), with healthy intervals between, so no provider stays healthy throughout. The sticky fallback runs from each starting provider in every trial, beside the Lasso arms on the same trace, and is compared from each start separately. Other settings follow `latest-reads`.

### Scoring

Each scheduled read counts once and gets one outcome, checked in this order:

| outcome | meaning |
|---|---|
| `missed` | no answer or an error, and no upstream ever received the read ("never dispatched" in the tables) |
| `timeout` | the client gave up with no answer |
| `refused` | an error answer, HTTP or JSON-RPC |
| `wrong` | a result that is not a value the chain holds (in `latest-reads-v2`, for the read's own input), a block above the reference head when it arrived, a mismatched id or a failed kit check |
| `stale` | a correct result for a block more than the tolerance below the reference head at arrival |
| `late` | fresh and correct, after the deadline |
| `fresh` | fresh and correct within the deadline: the only outcome that earns credit |

The reference head comes from the mock chain, a function of time that every mock instance and the scorer share; no arm's answer or route choice feeds it. The score is fresh reads divided by scheduled reads.

Every upstream JSON-RPC call the mocks log counts against the allowance, from the mocks' start to their stop: client reads, failed attempts, retries, hedges, and the proxy's own health checks, head polls and probes. Calls that carry a scheduled read's tag are client calls; the rest are background calls. When a mock stops it writes `upstream-receipt.json`, its own count of calls per upstream, tagged and untagged, kept apart from the log. A run is inconclusive when:

- a scenario, arm and repeat in the run's `plan.json` has no run, including every run of a planned workload;
- the upstream log or its receipt is missing, they disagree on any upstream's calls, or a log entry has no time or cannot be parsed;
- a read answered with a result has no successful upstream answer logged by the time the client received it;
- a scheduled read has no record, or the run used another spec or trace;
- a client record does not match its read's frozen arrival (scheduled time, method, client burst and tag), has missing or out-of-order times, a recorded latency or start offset that disagrees with them, or repeats a read;
- the run's metadata or its mock's identity token names another scenario, arm, repeat or arrival rate than where the run sits;
- the reference chain is missing;
- the run's mocks answered in another format than the spec names, such as block-only answers under `latest-reads-v2`;
- the runner started any read more than 100 ms after its scheduled arrival.

These checks catch a single edited field or a run moved to another place; they do not authenticate edits made consistently across the client and upstream files.

An inconclusive run is unmeasured: it gets no score and no `reads.jsonl`, and every worst repeat, sum, mean, difference and verdict that needs it shows `unmeasured` or `inconclusive` instead. A comparison with an inconclusive repeat is inconclusive. To check that a damaged log is caught, copy a scored results directory, cut one arm's `upstream.jsonl` to 20 lines, empty it, or delete it or its `upstream-receipt.json`, and score the copy: that arm's checks all come back `incomplete`.

`workload.md` reports, per scenario:

- the score per repeat and the worst repeat, each reason a read earned nothing, client calls per read, background calls, and two p99s. p99 usable is over every scheduled read, from scheduled arrival to a fresh, correct answer, late or not, and is unbounded when more than 1% of reads never got one. p99 answer is over every read that got any answer, result or error.
- reads by phase, when the spec names phases.
- verdicts for each Lasso arm against each baseline: win, loss, tie (under 2 points in every repeat), mixed, or inconclusive, with the reads lost and won in each repeat. A win by an arm over the allowance is reported as such and does not count.
- for a load sweep, each arm's score and calls per read at every level and where a verdict changes.
- the score with the deadline and the tolerance moved one at a time, and which verdicts change.

`workload.json` holds the same numbers per run and one check per scenario, arm and repeat: `workload.complete_trace`, `workload.within_budget`, and `workload.fresh_within_deadline` for the Lasso arms against the baseline to beat. `losses.jsonl` holds every read a Lasso arm did not credit where a baseline did, with both arms' client rows and upstream calls.

### Limitations

- The workloads and their thresholds are synthetic. They come from assumed applications, not recorded traces, and say nothing about adoption or production behavior.
- In `latest-reads` and `hang-and-lag` every fault lands on up1, the quickest upstream, which the fallback tries first. A result against the fallback there holds only for that order; `rotating-lag` varies it.
- The mocks have no propagation delay, so an honest upstream always serves the current head.
- In `latest-reads`, `hang-and-lag` and `rotating-lag`, answers encode only their block, so the oracle catches wrong blocks, future blocks, malformed values and mismatched ids, not an answer swapped between two reads at the same block. `latest-reads-v2` catches that swap too.
- Every arm runs on one machine at the same time, each with its own mocks. A busy host slows them all and can make a run inconclusive. An outbound connection from any program can take a port inside the host's ephemeral range, so a `PORT_BASE` block inside that range can fail a run before it starts, which scores as inconclusive. See `PORT_BASE` under [Environment](#environment).

## Environment

| variable | meaning |
|---|---|
| `LASSO_REL` | Lasso release directory for `lasso*` candidates. Unset, `run.sh` downloads this checkout's release. |
| `ENDPOINT_URL` | your endpoint's URL. Needed for `endpoint`; when it is set, `run.sh` adds `endpoint` to the default candidates. |
| `ENDPOINT_CMD` | optional command that starts your endpoint for each run. |
| `ENDPOINT_WAIT_S` | how long to wait for a started proxy, your endpoint or the first `UPSTREAMS` URL to answer (default 120). |
| `QUALIFY` | a qualification spec in `qualify/` or a path. Sets the default scenarios, candidates and repeats, and gives the run a qualification verdict. |
| `CANDIDATES` | comma-separated candidates for `run.sh` (default `direct,race2,lasso,lasso-fastest,lasso-bf`, or the spec's candidates and arms). |
| `TRIAL_LEARNING_OFF` | set to `1` to run `lasso-learned` with all four learned effects off and keep its bars active. |
| `REPEATS`, `DURATION` | `run.sh` repeats (default 3, or the spec's) and seconds per scenario (default 180). |
| `OUT` | `run.sh` results directory (default `scripts/trial/results/<UTC time>`). It must not exist yet; `run.sh` refuses an existing one. |
| `PORT_BASE` | first port the kit uses (default 24000). `endpoint` uses `PORT_BASE` to `PORT_BASE + 59` and every other candidate the next 60 ports in list order, so a run with N other candidates uses ports up to `PORT_BASE + 60 * (N + 1) - 1` (24479 for the seven arms of `latest-reads`). Keep the block below the host's ephemeral range (macOS from 49152, Linux from 32768 by default) and check it is free first, for example `lsof -nP -iTCP:24000-24479`, which should print nothing. |
| `RUN_ID`, `RESULTS_DIR` | `runner.mjs` run name (default: the scenario and the UTC time) and parent directory (default `scripts/trial/results/runs`). The runner refuses a run directory that already exists. |
| `IDLE_S` | overrides the 600 s idle length of S8 and S10. |
| `BLOCK_PATTERN` | `burst` makes the mock chain alternate 10 s of 250 ms blocks with 10 s of 2 s blocks, in scenarios that don't set `blocks` themselves. |
| `LASSO_PROBE_MS`, `LASSO_MONITORING` | Lasso `monitoring` settings for the trial chain; the second takes JSON. Unset leaves Lasso's defaults. |
| `UPSTREAMS`, `CHAIN_ID`, `BLOCK_TIME_MS` | real-endpoint mode, see below. |

## Changing faults by hand

Each candidate's mock process has a control port at `PORT_BASE + 60 * i + 49`. `endpoint` has `i` 0; every other candidate has its place in the run's candidate list, counting from 1. `GET /` returns the run's identity token and every instance's settings; `POST /config/<instance>` merges JSON into one instance. With the default `PORT_BASE` and candidates, the `lasso` candidate is third and its control port is 24229:

```sh
curl -X POST localhost:24229/config/up1 -d '{"hang": true}'
curl -X POST localhost:24229/config/up1 -d '{"hang": false, "behind": 5, "rate_429": 0.3}'
```

Settings: `latency_ms`, `jitter`, `behind` (blocks), `stall` (freeze the head), `rate_429` (fraction), `refuse_methods` (list), `hang`, `send_timeout` (hang on sends only), `max_range` (`eth_getLogs` block cap), `range_error` (`{code, message}`, `{cap}` in the message is replaced), `hang_every` (hold every Nth tagged read), `omit_log` (leave the first log out of each `eth_getLogs` answer), `read_error_share` (fraction of tagged reads answered with a retryable JSON-RPC error), `state_depth` (blocks of state kept), `false_error` (`{method, match, code, message}`: answer that method with that error when its JSON params contain `match`), `chain_id`. Timed switches in S2m, S2r, S4m, S9m and S11 use the same endpoint.

## Real endpoints

```sh
UPSTREAMS=https://rpc-a.example,https://rpc-b.example,https://rpc-c.example CHAIN_ID=137 BLOCK_TIME_MS=2000 \
  node scripts/trial/runner.mjs R direct,race2,lasso-fastest,lasso-bf 180
```

`direct` uses the first URL and `race2` the first two. The workload takes its head from polling the first URL once a second, and its receipt reads use transactions mined at least 3 blocks below that head, refreshed every 15 s. Without mocks the tables report success, errors and latency only. A real chain gives the kit no independent truth to compare logs with, so it does not check `eth_getLogs` results there: it cannot tell an answer that dropped an event from a genuinely empty window, and it draws no conclusion from an empty answer. Upstream calls, stale reads and backwards answers need the mock logs and clock, so they show as n/a and stay out of repeat checks. To try this mode without public endpoints, start `node scripts/trial/mock.mjs <config.json>` yourself and pass its URLs as `UPSTREAMS` with `CHAIN_ID=137`. Each candidate sends 900 requests in 3 minutes (`race2` sends that to two endpoints), so mind rate limits.

The URLs are written into the configuration files under `results/<run>/`. If they contain keys, remove those files before sharing anything but `results.json` and `tables.md`. The runner prints the same warning.

## Live mainnet comparison

```sh
scripts/trial/live.sh --out scripts/trial/results/live-<name>
```

`live.sh` runs Lasso, the pinned baseline router and client in `live/pins.json`, and each upstream alone against Ethereum mainnet through a recording proxy, on three read-only app workloads defined in `live/apps.mjs`. Upstreams are the keyless public endpoints from `config/profiles/public.yml`. A default run takes about 6 minutes: 30 s of settling, then a short warm-up round and 8 scored rounds of about 35 s each, plus downloads on the first run. `--help` lists every option and environment variable.

It needs:

- Node.js 22 or later, the version CI uses.
- macOS on Apple silicon or Linux on x86_64 or aarch64, the platforms with a pinned Lasso archive.
- npm. The first run that includes the pinned client installs it from `live/viem/package-lock.json` with `npm ci --ignore-scripts`.
- Network access to GitHub releases for the pinned Lasso archive and router binary, to the npm registry, and to the upstreams. Downloads are kept in `LIVE_CACHE` and checked against `live/pins.json` on every run.
- `tar`, and against real upstreams `lsof`, which the runner uses to check that nothing listens beyond loopback.

A default `--mock` run starts only the direct candidates, so it needs no downloads, npm or network.

Bear in mind:

- `--mock` runs against two local mock upstreams instead of mainnet, and `--pilot` marks a small exploratory run. Neither writes `ROUTING_PROOF_OUTPUT`. A mock run starts only the direct candidates (`direct-mock1`, `direct-mock2`) unless `--candidates` names the others, as listed in `--help`, or is `all`; naming them downloads and starts Lasso and the pinned router and client against the mocks too.
- `ROUTING_PROOF_DIR` overrides `--out`.
- `--region` or `LIVE_REGION` sets the recorded region; without either it is `unspecified`.
- Against real upstreams, the gap, dispatch and rate-limit caps have fixed bounds. The proxy forwards read-only methods only and holds every sender to an upstream that answers 429 for its `Retry-After` time.
- Each upstream has a rate ceiling in `live/pins.json`: requests in any sliding one-second window, with its published source or the reason for a conservative default. Batch elements count one each. Every request to an upstream passes one shared first-in, first-out limiter, whichever candidate or check sent it. The window is measured at the proxy's grant, not at the upstream, so differences in connection setup or network delay can let the upstream count more than the ceiling in its own second. Until shutdown the limiter delays a send and never drops one its sender still waits for; a request whose sender gives up while queued never goes upstream and frees its place, and requests still queued at shutdown are dropped and logged as `closed`. `calls.ndjson` marks each dispatch it held with `paced` and `queuedMs`, and the summary's `rateCeilings` gives each upstream's busiest one-second window. Because the limiter is shared, one candidate's traffic can delay another's, so a workload in which it delayed any late, wrong or error action is inconclusive, including a request a router gave up on while it waited; result rows count `limiterDelayed` and `limiterDelayedNotUseful` actions either way.
- `LIVE_HOLD_FILE` names a hold file, or a colon-separated list of them; unset means no hold check. The proxy checks it before every forward to an upstream: candidate requests, retries and hedges, eligibility and reference reads. If a hold file exists at start, the run exits 3 without sending. If one appears mid-run, sending stops, the summary is written as an early stop (`earlyStop: true`, every verdict inconclusive), and the run exits 3.
- Lasso comes from the pinned release archive. The runner edits one line of the unpacked copy's `runtime.exs` so it binds loopback, records that diff in `provenance.json`, and refuses to run if anything listens beyond loopback.

Each run directory keeps `summary.json`, `provenance.json`, `frozen/` (configs and scoring, hashed before the first request), `calls.ndjson` (every proxy dispatch), `requests.ndjson`, `references.ndjson`, `outcomes.ndjson`, `throttles.ndjson` and `logs/`, with absolute paths and non-loopback addresses stripped. `node scripts/trial/live/rescore.mjs <run directory>` scores a finished run again with the current scoring code and writes `summary.rescored-v<version>.json` beside the original. Results from different scoring versions are never pooled.

`node --test scripts/trial/live/live.test.mjs` runs the scoring and mock tests. `LIVE_FULL_MOCK=1 LASSO_ARCHIVE=<archive>` adds one that starts every router against the mocks.

To check before a real run that every candidate starts on your machine, run them all against the mocks:

```sh
scripts/trial/live.sh --mock --candidates all --out scripts/trial/results/mock-all
```

It downloads what a real run needs, so the first time takes longer; after that it takes about a minute. It prints `viem ready`, then the same round and verdict lines as below, with `60/60 actions sent` per round, and exits 0. Its verdicts are `inconclusive` too, because the second mock's wrong answers leave more than 10% of actions unverifiable.

A healthy default `--mock` run takes about 15 seconds and exits 0. It prints the run directory, both mocks as `eligible`, the warm-up round, 8 round lines with every action sent (`24/24 actions sent` for the two default candidates), one verdict line per workload and the summary path. Every verdict is `inconclusive`, and that is expected. Lasso runs only when `--candidates` names it, and the second mock answers every 7th state read wrongly, so the reference reads often disagree and more than 10% of each candidate's actions are unverifiable. A run with fewer `--rounds` can also fall below the verdict floor.

`<candidate> call counts disagree (counter N, log N, categorized N)` means the run counted that candidate's upstream dispatches three ways and got different numbers: the proxy's counter, the forwarded lines in `calls.ndjson`, and the lines scoring sorted into setup, teardown, requests, retries, hedges and probes. The proxy logs every dispatch it counts, including those still in flight when it closes, so the three should match. When they do not, the call evidence is incomplete and every workload in the run is inconclusive. Check that `calls.ndjson` is complete and is the file the run wrote; a rescore takes the counter from `provenance.json` and the log from `calls.ndjson`. If `log` and `categorized` differ, the scoring code dropped or double-counted a dispatch, and rescoring the run directory reproduces it.

### Daily run on GitHub Actions

`.github/workflows/daily-comparison.yml` runs `live.sh --chain ethereum` once a day on a GitHub-hosted `ubuntu-24.04` runner, from `main` only. Setting the repository variable `DAILY_COMPARISON_ENABLED` to `true` is the decision to publish results: each accepted day's summary carries per-workload verdicts and lands, with its evidence, on the public `daily-comparison-data` branch. Without the variable nothing runs, and a manual dispatch fails. The runner code comes from the commit pinned in the workflow's `RUNNER_SHA`, not from the workflow's own ref, so changes on `main` cannot change what is measured or how it is scored; the workflow and `scripts/trial/daily/` themselves come from `main`. Runs never overlap and are never retried.

The workflow only adds commits and never force-pushes, but GitHub does not stop anyone else from rewriting the branch. So the first step, before setting the variable, is a repository ruleset that blocks force pushes and deletion of the data branch for everyone, with no bypass:

```json
{"name":"daily-comparison-data is append-only","target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["refs/heads/daily-comparison-data"],"exclude":[]}},"rules":[{"type":"non_fast_forward"},{"type":"deletion"}],"bypass_actors":[]}
```

```sh
gh api -X POST repos/<owner>/<repo>/rulesets --input ruleset.json
```

`scripts/trial/daily/run.sh` sends everything the runner prints to a file that is never stored, since Actions logs are public. It refuses the attempt if `ss` takes no sample or sees a new listener beyond loopback. The workflow step `exec`s it, so when a step timeout or cancellation makes Actions signal the step (SIGINT, then SIGTERM, then a kill of whatever is left), `run.sh` gets the signals, passes the first on to the runner as SIGTERM, and waits for the runner's cleanup. If the cleanup outlasts Actions' grace period, what remains is killed and the attempt is refused as stopped before `run.sh` recorded the runner's exit.

`store.sh stage` judges the attempt on the runner and keeps its evidence only when it would be accepted. The comparison job has no token; it uploads what `stage` kept, as a one-day artifact, to a separate job that alone can write to the repository. That job refuses an artifact holding any file outside the fixed list.

`scripts/trial/daily/store.sh` stores only files on a fixed list. The first accepted live summary for a UTC day becomes `days/<YYYY-MM-DD>.json` (at most 512 KiB), and its evidence goes to `days/evidence/<run>/`, where `<run>` is the summary's `startedAt` without separators or milliseconds plus `-daily`: `provenance.json`, `frozen/` (the files its `SHA256SUMS` names), `calls.ndjson`, `requests.ndjson`, `references.ndjson`, `outcomes.ndjson`, `throttles.ndjson`, and the store's own `run.json` and `checks.json`. Runner and router logs, data directories, crash dumps and the unpacked release are never stored. Error text from upstreams, routers and transports is replaced by its JSON-RPC code and a category from `scripts/trial/daily/redact.jq`, in the summary and the evidence alike; scoring needs only whether a request failed, so a rescore reproduces every result. What stays is not private:

- the header values of rate-limit replies in `throttles.ndjson`, 429s and JSON-RPC rate-limit errors alike;
- the public upstream and release URLs;
- loopback listener addresses;
- the frozen configurations;
- the workflow run's URL.

Every other attempt, failed or refused, stores only `run.json`, with a one-line `reason`, and `checks.json` under `attempts/<id>/`. A run that is cancelled stores nothing. The store only adds files and never force-pushes; if the branch moved, it retries once from a fresh clone. The recorded region says what the job is told about its runner: its image and, when Azure's instance metadata answers, the datacenter region. The workflow does not choose the region.

`.github/workflows/daily-comparison-check.yml` checks all of this in mock mode on pull requests that touch it:

- `scripts/trial/daily/store.test.sh` runs against a local repository.
- `run.test.sh` signals the daily workflow's own run step, started the way Actions starts it, with a stand-in runner.
- `rescore.test.sh` rescores exactly the allow-listed files of a mock run, including a run with a rate-limiting and a dead upstream.

## Output

Before a run starts, the kit checks that every port the candidate will use is free, including ports meant to stay closed, and that the mock answering its control port is the one it just started. A busy port fails the run.


`results.json` and `tables.md` are the outputs to share. `analyze.mjs` passes every string in them through one sanitizer: it replaces the values of `UPSTREAMS`, `ENDPOINT_URL` and `ENDPOINT_CMD`, any URL, or dotted host or IP with a port and no scheme (such as `rpc.example:8545`), whose host is not 127.0.0.1, localhost or ::1, and any absolute local path with a placeholder, and strips user names and passwords from loopback URLs. A failed run's error appears as its first line only, without the executable or file it names. The per-run directories keep the generated configuration, logs and full errors as they were.

A downloaded archive and its unpacked release are in `release/` in the results directory. `results/<run>/<candidate>/` holds `client.jsonl` (one line per client request), `upstream.jsonl` (a `call` line when each upstream request arrives and an `outcome` line, `ok`, `error`, `429` or `hang`, when it is settled; a call with no outcome line counts as `unanswered`), `meta.json`, `proxy.log`, `mock.log`, and `resources.json` for idle scenarios. `analyze.mjs` reads `.jsonl.gz` files too.

In the tables, a read is stale when its block is 2 or more blocks older than the true head when the answer arrived. "Backwards" counts answers older than one received earlier (in brackets, older by more than one block). Upstream calls per tagged request count every upstream call that carried the request's tag, including retries and hedges.
