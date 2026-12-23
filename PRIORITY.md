# Side request: stopped

This branch sends one copy of a slow client read to the next upstream and answers with the first success. It is stopped, and nothing more is built on it. The `side-option1` tag (`bcdbcaf1e`) is the version without the head check.

## Why it fails

- **The head check turns the side request off when it is needed.** At the moving head the side request only goes to an upstream whose head, in the same head round, is not behind the first upstream's. When peers see blocks a little later than the first upstream, the check refuses them.
- **Cut reads hide the hang from the circuit breaker.** A cut read counts as neutral to the breaker. So while the side request works, the hung upstream's circuit never starts counting. When the check stops the side request, main's loss window comes back, just later.
- **The 2 s chain row on `/priority`** (run 51274288494) shows both:

  | | lost reads | under 1 s | older than the first upstream's head |
  |---|---|---|---|
  | branch | 11 to 17 (7) | 53 of 60 | 7 |
  | main | 1 to 6 (6) | 54 of 60 | 14 |

  Main answered reads 11 to 17 in 1 to 3 ms.
- **A hang longer than head freshness is neither fixed nor explained.** 85 of 128 answers were below the first upstream's last head: 10005 against 10006, from about 204 ms, until about 48 s.
  - Best guess, unconfirmed: the test froze the "stuck" peer in the same instant the first upstream hung. Its `newHeads` head may already have reached 10006 while its HTTP answers were set to 10005, so Lasso saw it level with the first upstream until its head went stale.
- **A connection-limit row fails on both sides.** Turning head observation on gave head polls the provider's one lease.

## What it did well

- The first reads of a hang were answered in about 205 ms. On `/priority` main waits 1.2 s on each one (30 of 30), and loses them when the read's deadline is shorter than the attempt's cut.
- On load-balanced, with one provider hanging one read in ten, p99 was 225 ms against main's 1,224 ms.
- It added no extra sends on healthy routes, and kept within the provider's request budget and connection limit.
- Cut reads opened no circuit.

## What is left on main without it

| route | slow or lost reads at the start of a hang | source |
|---|---|---|
| default | Harness: 1 read at 1.2 s, then 1 to 2 ms, none lost. Fly, 3 runs: 2, 2 and 1 of 120 lost at about 3.05 s each. | runs 51269160632 and 51274288494; Fly on `f0e570034` |
| `/priority` | Harness: all 30 hung reads at 1.2 s, none lost. With a 2 s read deadline: 6 lost before the upstream leaves the route. Past head freshness: all 31 lost and the upstream never leaves. Fly: all 60 hung `eth_call` reads over 3 s. | same runs; Fly on `f0e570034` |
| load-balanced | No hung-first row. One read in ten hanging: p99 1,224 ms. | same runs |

- In the Fly runs, every case recovered within about 1 s.
- The harness rows ran main at `da4d3f86b`, and the Fly reruns ran `f0e570034`. Which of the harness rows predate the per-attempt timeout change is not established.
- No existing data shows the start of a hang on load-balanced, or why the past-freshness `/priority` row never drops the hung upstream.

## One untested idea, not built

A cut read could ask for the same quick health check a timed-out read gets (`ProbeCoordinator.probe_soon`). The catch: that check is HTTP `eth_chainId`, and only two probe timeouts open a circuit. So a provider that hangs on reads but answers `eth_chainId` passes every check and its circuit never opens. It would catch only providers that hang on everything.
